//
//  AmazonBedrockClient.swift
//  leanring-buddy
//
//  Direct Amazon Bedrock Runtime Converse API client supporting both:
//    1. IAM Access Keys with AWS Signature Version 4 (SigV4) via CryptoKit
//    2. Amazon Bedrock API Keys (AWS_BEARER_TOKEN_BEDROCK) via Bearer auth
//
//  Translates Troll's OpenAI-compatible message/tool/screenshot format into
//  `POST /model/{modelId}/converse` and maps the response back so TrollAgent
//  and background utilities work identically without OpenRouter.
//

import CryptoKit
import Foundation

nonisolated enum AmazonBedrockError: LocalizedError {
    case invalidEndpoint(String)
    case missingCredentials
    case httpError(statusCode: Int, errorType: String?, message: String)
    case unexpectedResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let details):
            return "Invalid Amazon Bedrock endpoint: \(details)"
        case .missingCredentials:
            return "No AWS Bedrock credentials found. Add AWS_BEARER_TOKEN_BEDROCK or AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY to the .env file."
        case .httpError(let statusCode, let errorType, let message):
            let typePrefix = errorType.map { "[\($0)] " } ?? ""
            return "Amazon Bedrock API error (HTTP \(statusCode)): \(typePrefix)\(message)"
        case .unexpectedResponse(let preview):
            return "Unexpected Amazon Bedrock response: \(preview)"
        }
    }
}

nonisolated struct AmazonBedrockClient: Sendable {
    enum Auth: Equatable, Sendable {
        case bearerToken(String)
        case sigV4(accessKeyID: String, secretAccessKey: String, sessionToken: String?)
    }

    let baseURL: String
    let region: String
    let modelID: String
    let auth: Auth

    /// Characters left unencoded in an AWS URI path segment (RFC 3986 unreserved).
    private static let awsPathSegmentAllowed: CharacterSet = {
        var set = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return set
    }()

    /// Characters left unencoded when normalizing CanonicalURI in SigV4 (matches `botocore.auth.SigV4Auth._normalize_url_path`).
    private static let sigV4CanonicalPathAllowed: CharacterSet = {
        CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/~")
    }()

    static func percentEncodePathSegment(_ rawSegment: String) -> String {
        rawSegment.addingPercentEncoding(withAllowedCharacters: awsPathSegmentAllowed) ?? rawSegment
    }

    static func canonicalURIForSigV4(wirePath: String) -> String {
        let normalized = wirePath.isEmpty ? "/" : wirePath
        return normalized.addingPercentEncoding(withAllowedCharacters: sigV4CanonicalPathAllowed) ?? normalized
    }

    func converseURL() throws -> URL {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let encodedModelID = Self.percentEncodePathSegment(modelID)
        let urlString = "\(trimmedBase)/model/\(encodedModelID)/converse"
        guard let url = URL(string: urlString), url.host != nil else {
            throw AmazonBedrockError.invalidEndpoint(urlString)
        }
        return url
    }

    func complete(
        messages: [[String: Any]],
        tools: [[String: Any]],
        maximumOutputTokens: Int = 1500,
        session: URLSession
    ) async throws -> ChatCompletionsClient.Reply {
        let requestBody = try Self.buildConverseRequestBody(
            messages: messages,
            tools: tools,
            maximumOutputTokens: maximumOutputTokens
        )
        let bodyData = try JSONSerialization.data(withJSONObject: requestBody)
        let url = try converseURL()

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = bodyData

        switch auth {
        case .bearerToken(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .sigV4(let accessKeyID, let secretAccessKey, let sessionToken):
            Self.signSigV4Request(
                &request,
                bodyData: bodyData,
                accessKeyID: accessKeyID,
                secretAccessKey: secretAccessKey,
                sessionToken: sessionToken,
                region: region,
                service: "bedrock",
                date: Date()
            )
        }

        let (responseData, response) = try await session.data(for: request)
        let httpResponse = response as? HTTPURLResponse
        let statusCode = httpResponse?.statusCode ?? -1
        guard (200...299).contains(statusCode) else {
            let errorType = httpResponse?.value(forHTTPHeaderField: "x-amzn-errortype")
            let errorMessage = Self.extractErrorMessage(from: responseData)
            throw AmazonBedrockError.httpError(
                statusCode: statusCode,
                errorType: errorType,
                message: errorMessage
            )
        }

        return try Self.parseConverseResponse(responseData)
    }

    // MARK: - AWS Signature Version 4 (SigV4)

    static func signSigV4Request(
        _ request: inout URLRequest,
        bodyData: Data,
        accessKeyID: String,
        secretAccessKey: String,
        sessionToken: String? = nil,
        region: String,
        service: String = "bedrock",
        date: Date = Date()
    ) {
        guard let url = request.url, let host = url.host else { return }

        let utcTimeZone = TimeZone(secondsFromGMT: 0)!
        let amzDateFormatter = DateFormatter()
        amzDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        amzDateFormatter.timeZone = utcTimeZone
        amzDateFormatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let amzDate = amzDateFormatter.string(from: date)
        let shortDate = String(amzDate.prefix(8))

        let method = (request.httpMethod ?? "POST").uppercased()
        let wirePath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        let canonicalURI = canonicalURIForSigV4(wirePath: wirePath)
        let canonicalQueryString = url.query ?? ""

        // Keep exact content-type header value set on the request (defaulting to application/json).
        let contentType = request.value(forHTTPHeaderField: "Content-Type") ?? "application/json"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(host, forHTTPHeaderField: "Host")
        request.setValue(amzDate, forHTTPHeaderField: "X-Amz-Date")

        var headersToSign: [(name: String, value: String)] = [
            ("content-type", contentType.trimmingCharacters(in: .whitespacesAndNewlines)),
            ("host", host.lowercased()),
            ("x-amz-date", amzDate)
        ]
        if let sessionToken, !sessionToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmedToken = sessionToken.trimmingCharacters(in: .whitespacesAndNewlines)
            request.setValue(trimmedToken, forHTTPHeaderField: "X-Amz-Security-Token")
            headersToSign.append(("x-amz-security-token", trimmedToken))
        }
        headersToSign.sort { $0.name < $1.name }

        let canonicalHeaders = headersToSign.map { "\($0.name):\($0.value)\n" }.joined()
        let signedHeaders = headersToSign.map(\.name).joined(separator: ";")
        let payloadHash = sha256Hex(bodyData)

        let canonicalRequest = [
            method,
            canonicalURI,
            canonicalQueryString,
            canonicalHeaders,
            signedHeaders,
            payloadHash
        ].joined(separator: "\n")

        let credentialScope = "\(shortDate)/\(region)/\(service)/aws4_request"
        let stringToSign = [
            "AWS4-HMAC-SHA256",
            amzDate,
            credentialScope,
            sha256Hex(Data(canonicalRequest.utf8))
        ].joined(separator: "\n")

        let kSecret = Data(("AWS4" + secretAccessKey).utf8)
        let kDate = hmacSHA256(key: kSecret, message: Data(shortDate.utf8))
        let kRegion = hmacSHA256(key: kDate, message: Data(region.utf8))
        let kService = hmacSHA256(key: kRegion, message: Data(service.utf8))
        let kSigning = hmacSHA256(key: kService, message: Data("aws4_request".utf8))
        let signature = hexString(hmacSHA256(key: kSigning, message: Data(stringToSign.utf8)))

        let authorization = "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(credentialScope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
    }

    private static func sha256Hex(_ data: Data) -> String {
        hexString(Data(SHA256.hash(data: data)))
    }

    private static func hmacSHA256(key: Data, message: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
        return Data(code)
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - OpenAI <-> Bedrock Converse Translation

    /// Translates OpenAI-style chat/tool messages into Amazon Bedrock Runtime `Converse` JSON.
    static func buildConverseRequestBody(
        messages: [[String: Any]],
        tools: [[String: Any]],
        maximumOutputTokens: Int
    ) throws -> [String: Any] {
        var systemBlocks: [[String: Any]] = []
        var converseMessages: [[String: Any]] = []

        func appendTurn(role: String, blocks: [[String: Any]]) {
            guard !blocks.isEmpty else { return }
            if let lastIndex = converseMessages.indices.last,
               (converseMessages[lastIndex]["role"] as? String) == role,
               var existingBlocks = converseMessages[lastIndex]["content"] as? [[String: Any]] {
                existingBlocks.append(contentsOf: blocks)
                converseMessages[lastIndex]["content"] = existingBlocks
            } else {
                converseMessages.append([
                    "role": role,
                    "content": blocks
                ])
            }
        }

        for message in messages {
            let role = (message["role"] as? String) ?? "user"
            switch role {
            case "system":
                let text = extractPlainText(from: message["content"])
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    systemBlocks.append(["text": text])
                }

            case "user":
                let blocks = convertOpenAIContentToConverseBlocks(message["content"])
                appendTurn(role: "user", blocks: blocks)

            case "assistant":
                var blocks: [[String: Any]] = []
                let text = extractPlainText(from: message["content"])
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blocks.append(["text": text])
                }
                if let toolCalls = message["tool_calls"] as? [[String: Any]] {
                    for toolCall in toolCalls {
                        guard let callID = toolCall["id"] as? String,
                              let function = toolCall["function"] as? [String: Any],
                              let name = function["name"] as? String else { continue }
                        let inputObject = parseToolArgumentsObject(function["arguments"])
                        blocks.append([
                            "toolUse": [
                                "toolUseId": callID,
                                "name": name,
                                "input": inputObject
                            ]
                        ])
                    }
                }
                appendTurn(role: "assistant", blocks: blocks)

            case "tool":
                guard let callID = message["tool_call_id"] as? String else { continue }
                let resultText = extractPlainText(from: message["content"])
                let nonEmptyText = resultText.isEmpty ? "(empty)" : resultText
                appendTurn(
                    role: "user",
                    blocks: [[
                        "toolResult": [
                            "toolUseId": callID,
                            "content": [["text": nonEmptyText]],
                            "status": "success"
                        ]
                    ]]
                )

            default:
                let blocks = convertOpenAIContentToConverseBlocks(message["content"])
                appendTurn(role: "user", blocks: blocks)
            }
        }

        if converseMessages.isEmpty {
            converseMessages.append(["role": "user", "content": [["text": "Hello."]]])
        } else if (converseMessages.first?["role"] as? String) != "user" {
            converseMessages.insert(["role": "user", "content": [["text": "Continue."]]], at: 0)
        }

        let enablePromptCaching = !tools.isEmpty
        if enablePromptCaching, !systemBlocks.isEmpty {
            systemBlocks.append(["cachePoint": ["type": "default"]])
        }

        if enablePromptCaching {
            // Add a user-turn cache checkpoint only right after a text block
            // (Bedrock raises ValidationException if cachePoint immediately
            // follows a toolResult or image block).
            for messageIndex in converseMessages.indices.reversed() {
                guard (converseMessages[messageIndex]["role"] as? String) == "user",
                      var blocks = converseMessages[messageIndex]["content"] as? [[String: Any]],
                      let lastTextBlockIndex = blocks.lastIndex(where: { $0["text"] != nil }) else {
                    continue
                }
                blocks.insert(["cachePoint": ["type": "default"]], at: lastTextBlockIndex + 1)
                converseMessages[messageIndex]["content"] = blocks
                break
            }
        }

        var body: [String: Any] = [
            "messages": converseMessages,
            "inferenceConfig": [
                "maxTokens": maximumOutputTokens
            ]
        ]
        if !systemBlocks.isEmpty {
            body["system"] = systemBlocks
        }

        if !tools.isEmpty {
            var bedrockTools: [[String: Any]] = tools.compactMap { openAITool in
                guard let function = openAITool["function"] as? [String: Any],
                      let name = function["name"] as? String else { return nil }
                let description = (function["description"] as? String) ?? ""
                let parameters = (function["parameters"] as? [String: Any]) ?? ["type": "object", "properties": [:]]
                return [
                    "toolSpec": [
                        "name": name,
                        "description": description,
                        "inputSchema": ["json": parameters]
                    ]
                ]
            }
            if !bedrockTools.isEmpty {
                if enablePromptCaching {
                    bedrockTools.append(["cachePoint": ["type": "default"]])
                }
                body["toolConfig"] = [
                    "tools": bedrockTools,
                    "toolChoice": ["auto": [:] as [String: Any]]
                ]
            }
        }

        return body
    }

    static func parseConverseResponse(_ responseData: Data) throws -> ChatCompletionsClient.Reply {
        guard let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let output = json["output"] as? [String: Any],
              let message = output["message"] as? [String: Any],
              let contentBlocks = message["content"] as? [[String: Any]] else {
            let preview = String(data: responseData.prefix(500), encoding: .utf8) ?? ""
            throw AmazonBedrockError.unexpectedResponse(preview)
        }

        var textParts: [String] = []
        var parsedToolCalls: [ChatCompletionsClient.ToolCall] = []
        var openAIToolCalls: [[String: Any]] = []

        for block in contentBlocks {
            if let text = block["text"] as? String {
                textParts.append(text)
            }
            if let toolUse = block["toolUse"] as? [String: Any],
               let callID = toolUse["toolUseId"] as? String,
               let name = toolUse["name"] as? String {
                let inputObject = toolUse["input"] ?? ([:] as [String: Any])
                let argumentsJSON: String
                if let inputData = try? JSONSerialization.data(withJSONObject: inputObject),
                   let jsonString = String(data: inputData, encoding: .utf8) {
                    argumentsJSON = jsonString
                } else {
                    argumentsJSON = "{}"
                }
                parsedToolCalls.append(
                    ChatCompletionsClient.ToolCall(
                        callID: callID,
                        functionName: name,
                        argumentsJSON: argumentsJSON
                    )
                )
                openAIToolCalls.append([
                    "id": callID,
                    "type": "function",
                    "function": [
                        "name": name,
                        "arguments": argumentsJSON
                    ]
                ])
            }
        }

        let joinedText = textParts.joined(separator: "\n")
        var openAIAssistantMessage: [String: Any] = [
            "role": "assistant",
            "content": joinedText
        ]
        if !openAIToolCalls.isEmpty {
            openAIAssistantMessage["tool_calls"] = openAIToolCalls
        }

        let usage = json["usage"] as? [String: Any]
        let inputTokens = usage?["inputTokens"] as? Int ?? 0
        let outputTokens = usage?["outputTokens"] as? Int ?? 0
        let cacheReadTokens = usage?["cacheReadInputTokens"] as? Int ?? 0
        let cacheWriteTokens = usage?["cacheWriteInputTokens"] as? Int ?? 0

        // Bedrock Converse splits cached reads into `cacheReadInputTokens` alongside
        // uncached `inputTokens` + `cacheWriteInputTokens`. Store total prompt tokens
        // cleanly so TrollSpendTracker applies the cached discount accurately.
        let totalPromptTokens = inputTokens + cacheReadTokens + cacheWriteTokens

        return ChatCompletionsClient.Reply(
            assistantMessage: openAIAssistantMessage,
            textContent: joinedText,
            toolCalls: parsedToolCalls,
            promptTokens: totalPromptTokens,
            completionTokens: outputTokens,
            cachedPromptTokens: cacheReadTokens,
            reportedCostInDollars: nil
        )
    }

    private static func extractPlainText(from rawContent: Any?) -> String {
        if let string = rawContent as? String {
            return string
        }
        if let parts = rawContent as? [[String: Any]] {
            return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        }
        return ""
    }

    private static func convertOpenAIContentToConverseBlocks(_ rawContent: Any?) -> [[String: Any]] {
        if let string = rawContent as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [["text": string]]
        }
        guard let parts = rawContent as? [[String: Any]] else { return [] }

        var blocks: [[String: Any]] = []
        for part in parts {
            let type = part["type"] as? String
            if type == "text", let text = part["text"] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                blocks.append(["text": text])
            } else if type == "image_url",
                      let imageURLDict = part["image_url"] as? [String: Any],
                      let urlString = imageURLDict["url"] as? String,
                      let parsedImage = parseDataURIImage(urlString) {
                blocks.append([
                    "image": [
                        "format": parsedImage.format,
                        "source": ["bytes": parsedImage.base64Data]
                    ]
                ])
            }
        }
        return blocks
    }

    private static func parseDataURIImage(_ dataURI: String) -> (format: String, base64Data: String)? {
        guard dataURI.hasPrefix("data:image/"),
              let commaRange = dataURI.range(of: ";base64,") else {
            return nil
        }
        let mimeSubtypeStart = dataURI.index(dataURI.startIndex, offsetBy: "data:image/".count)
        let rawFormat = String(dataURI[mimeSubtypeStart..<commaRange.lowerBound]).lowercased()
        let bedrockFormat = rawFormat == "jpg" ? "jpeg" : rawFormat
        let base64Payload = String(dataURI[commaRange.upperBound...])
        guard !base64Payload.isEmpty else { return nil }
        return (bedrockFormat, base64Payload)
    }

    private static func parseToolArgumentsObject(_ rawArguments: Any?) -> [String: Any] {
        if let dict = rawArguments as? [String: Any] {
            return dict
        }
        if let jsonString = rawArguments as? String,
           let data = jsonString.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return parsed
        }
        return [:]
    }

    private static func extractErrorMessage(from responseData: Data) -> String {
        if let json = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] {
            if let message = json["message"] as? String { return message }
            if let message = json["Message"] as? String { return message }
        }
        return String(data: responseData.prefix(500), encoding: .utf8) ?? "(empty error body)"
    }
}
