//
//  TrollMCPServer.swift
//  leanring-buddy
//
//  Exposes Troll's Mac tools (windows, UI clicks, typing, screenshots,
//  calendar, media, …) to Hermes Agent as an MCP server, so Hermes can be the
//  brain while Troll stays the hands, ears and mouth.
//
//    POST http://127.0.0.1:8765/mcp   (MCP "Streamable HTTP", JSON responses)
//    Authorization: Bearer <TROLL_MCP_TOKEN from ~/.hermes/.env>
//
//  Supported JSON-RPC methods: initialize, notifications/*, ping,
//  tools/list, tools/call. Listens on loopback only and rejects any request
//  without the token, so nothing on the network can drive the Mac.
//

import Foundation
import Network

@MainActor
final class TrollMCPServer {
    nonisolated static let port: UInt16 = 8765
    static let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    /// Runs a tool and returns its text (and a JPEG for screenshots).
    var executeTool: ((_ toolName: String, _ argumentsJSON: String) async -> (resultText: String, screenshotJPEGData: Data?))?

    private var listener: NWListener?
    private let accessToken: String
    private let toolDefinitions: [[String: Any]]

    init(accessToken: String, toolDefinitions: [[String: Any]]) {
        self.accessToken = accessToken
        self.toolDefinitions = toolDefinitions
    }

    func start() {
        guard listener == nil, !accessToken.isEmpty else { return }
        do {
            let parameters = NWParameters.tcp
            // Loopback only: other machines on the network cannot connect.
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: Self.port)!)
            parameters.allowLocalEndpointReuse = true
            let newListener = try NWListener(using: parameters)
            newListener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in self?.serve(connection) }
            }
            newListener.stateUpdateHandler = { listenerState in
                switch listenerState {
                case .ready: print("🔌 Troll MCP server listening on 127.0.0.1:\(Self.port)/mcp")
                case .failed(let listenerError): print("⚠️ Troll MCP server failed: \(listenerError)")
                default: break
                }
            }
            newListener.start(queue: .main)
            listener = newListener
        } catch {
            print("⚠️ Troll MCP server could not start: \(error.localizedDescription)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: HTTP

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .main)
        receiveRequest(on: connection, accumulatedData: Data())
    }

    /// Reads until the headers and the full Content-Length body have arrived.
    private func receiveRequest(on connection: NWConnection, accumulatedData: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] receivedData, _, isComplete, receiveError in
            Task { @MainActor in
                guard let self else { return }
                var requestData = accumulatedData
                if let receivedData { requestData.append(receivedData) }
                if receiveError != nil { connection.cancel(); return }

                guard let parsedRequest = Self.parseHTTPRequest(requestData) else {
                    if isComplete || requestData.count > 8_000_000 { connection.cancel() }
                    else { self.receiveRequest(on: connection, accumulatedData: requestData) }
                    return
                }
                let (statusCode, responseHeaders, responseBody) = await self.response(for: parsedRequest)
                Self.send(statusCode: statusCode, headers: responseHeaders, body: responseBody, on: connection)
            }
        }
    }

    struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    nonisolated static func parseHTTPRequest(_ requestData: Data) -> HTTPRequest? {
        let headerSeparator = Data("\r\n\r\n".utf8)
        guard let headerEndRange = requestData.range(of: headerSeparator),
              let headerText = String(data: requestData[..<headerEndRange.lowerBound], encoding: .utf8) else { return nil }
        var headerLines = headerText.components(separatedBy: "\r\n")
        let requestLineParts = headerLines.removeFirst().split(separator: " ")
        guard requestLineParts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for headerLine in headerLines {
            guard let colonIndex = headerLine.firstIndex(of: ":") else { continue }
            headers[headerLine[..<colonIndex].lowercased()] = headerLine[headerLine.index(after: colonIndex)...].trimmingCharacters(in: .whitespaces)
        }
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStartIndex = headerEndRange.upperBound
        guard requestData.count - bodyStartIndex >= contentLength else { return nil } // body not complete yet
        let body = requestData[bodyStartIndex..<(bodyStartIndex + contentLength)]
        return HTTPRequest(method: String(requestLineParts[0]), path: String(requestLineParts[1]), headers: headers, body: Data(body))
    }

    private static func send(statusCode: Int, headers: [String: String], body: Data, on connection: NWConnection) {
        let reasonPhrase = [200: "OK", 202: "Accepted", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 405: "Method Not Allowed"][statusCode] ?? "OK"
        var responseHead = "HTTP/1.1 \(statusCode) \(reasonPhrase)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (headerName, headerValue) in headers { responseHead += "\(headerName): \(headerValue)\r\n" }
        responseHead += "\r\n"
        connection.send(content: Data(responseHead.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    // MARK: MCP

    private func response(for httpRequest: HTTPRequest) async -> (Int, [String: String], Data) {
        guard httpRequest.path.hasPrefix("/mcp") else { return (404, [:], Data()) }
        guard httpRequest.headers["authorization"] == "Bearer \(accessToken)" else {
            print("⚠️ Troll MCP: rejected a request without the right token")
            return (401, [:], Data())
        }
        // No server-initiated stream (allowed by the spec): GET/DELETE are not offered.
        guard httpRequest.method == "POST" else { return (405, ["Allow": "POST"], Data()) }

        guard let rpcMessage = try? JSONSerialization.jsonObject(with: httpRequest.body) as? [String: Any],
              let rpcMethod = rpcMessage["method"] as? String else {
            return (400, ["Content-Type": "application/json"], Self.rpcError(id: nil, code: -32700, message: "Parse error"))
        }
        let rpcID = rpcMessage["id"]
        // Notifications have no id and get no JSON-RPC response.
        guard let rpcID else { return (202, [:], Data()) }
        let rpcParameters = rpcMessage["params"] as? [String: Any] ?? [:]

        let resultObject: [String: Any]
        switch rpcMethod {
        case "initialize":
            let requestedVersion = rpcParameters["protocolVersion"] as? String ?? Self.supportedProtocolVersions[0]
            resultObject = [
                "protocolVersion": Self.supportedProtocolVersions.contains(requestedVersion) ? requestedVersion : Self.supportedProtocolVersions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "troll-mac", "version": "1.0"],
                "instructions": "Troll's hands on the user's Mac: screenshots, windows across monitors, clicking and typing in apps, calendar, media, clipboard. Take a screenshot or list_ui_elements before clicking. ask_permission speaks a yes/no question to the user before anything irreversible."
            ]
        case "ping":
            resultObject = [:]
        case "tools/list":
            resultObject = ["tools": toolDefinitions.compactMap { toolDefinition -> [String: Any]? in
                guard let function = toolDefinition["function"] as? [String: Any],
                      let toolName = function["name"] as? String else { return nil }
                return [
                    "name": toolName,
                    "description": function["description"] as? String ?? "",
                    "inputSchema": function["parameters"] as? [String: Any] ?? ["type": "object", "properties": [String: Any]()]
                ]
            }]
        case "tools/call":
            guard let toolName = rpcParameters["name"] as? String, let executeTool else {
                return (200, ["Content-Type": "application/json"], Self.rpcError(id: rpcID, code: -32602, message: "Missing tool name"))
            }
            let toolArguments = rpcParameters["arguments"] as? [String: Any] ?? [:]
            let argumentsJSON = (try? JSONSerialization.data(withJSONObject: toolArguments)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            print("🔌 Hermes → Troll tool: \(toolName) \(argumentsJSON.prefix(160))")
            let (toolResultText, screenshotJPEGData) = await executeTool(toolName, argumentsJSON)
            var resultContent: [[String: Any]] = [["type": "text", "text": toolResultText]]
            if let screenshotJPEGData {
                resultContent.append(["type": "image", "data": screenshotJPEGData.base64EncodedString(), "mimeType": "image/jpeg"])
            }
            resultObject = ["content": resultContent, "isError": toolResultText.hasPrefix("Error")]
        default:
            return (200, ["Content-Type": "application/json"], Self.rpcError(id: rpcID, code: -32601, message: "Method not found: \(rpcMethod)"))
        }

        let responseBody = (try? JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": rpcID, "result": resultObject])) ?? Data()
        return (200, ["Content-Type": "application/json"], responseBody)
    }

    nonisolated static func rpcError(id: Any?, code: Int, message: String) -> Data {
        let errorObject: [String: Any] = ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
        return (try? JSONSerialization.data(withJSONObject: errorObject)) ?? Data()
    }
}
