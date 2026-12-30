//
//  OllamaNativeChat.swift
//  leanring-buddy
//
//  The local brain talks to Ollama's own /api/chat instead of its
//  OpenAI-compatible /v1/chat/completions, because only /api/chat takes a
//  context size and keep_alive.
//
//  Why (measured 2026-12-22, qwen3.5:4b-q4_K_M, Troll's real prompt =
//  9,888 tokens: system prompt + 61 tools + situation snapshot):
//  - /v1 ran with Ollama's default 4,096-token context and silently cut the
//    prompt to 2,050 tokens: 0 of 4 tasks called a tool ("Opening Safari
//    for you now, sir." and nothing happened). With num_ctx 16,384 on
//    /api/chat: 5 of 5 called the right tool.
//  - 32,768 tokens made every step re-read the whole prompt (24 s); 16,384
//    kept Ollama's prompt cache usable.
//  - Qwen3.5 is a hybrid model: Ollama can only resume from a checkpoint
//    near the end of an earlier prompt. `warmUpRequestBody` (system prompt +
//    tools + a stub) leaves one right at the end of the tools, so a new task
//    starts from there: first step 24 s → 4.2–4.8 s; re-warming after a task
//    takes 1.4 s. Done by TrollLocalBrain.
//
//  Troll's agent keeps its history in the OpenAI format; this file converts
//  on the way out and back, so the rest of the agent does not change.
//

import Foundation

nonisolated enum OllamaNativeChat {
    /// Large enough for Troll's ~10k-token prompt plus a task's steps; see above for why not more.
    static let contextLengthInTokens = 16_384
    /// The model (and its prompt cache) stays loaded this long after the last request.
    static let keepAliveDuration = "30m"
    static let warmUpUserText = "(warm-up: reply with one word)"

    /// http://127.0.0.1:11434/v1 → http://127.0.0.1:11434/api/chat
    static func chatURL(fromOpenAIBaseURL openAIBaseURL: String) -> URL? {
        var serverBaseURL = openAIBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if serverBaseURL.hasSuffix("/v1") { serverBaseURL = String(serverBaseURL.dropLast(3)) }
        return URL(string: serverBaseURL + "/api/chat")
    }

    static func requestBody(modelName: String, openAIMessages: [[String: Any]], tools: [[String: Any]], maximumOutputTokens: Int) -> [String: Any] {
        var requestBody: [String: Any] = [
            "model": modelName,
            "messages": nativeMessages(fromOpenAIMessages: openAIMessages),
            "stream": false,
            // Thinking spends the token budget before any tool call (measured
            // earlier with qwen3-vl: 1500 tokens, 72.7 s, no tool).
            "think": false,
            "keep_alive": keepAliveDuration,
            "options": [
                "num_ctx": contextLengthInTokens,
                "temperature": 0.2,
                "num_predict": maximumOutputTokens
            ] as [String: Any]
        ]
        if !tools.isEmpty { requestBody["tools"] = tools }
        return requestBody
    }

    /// The system prompt + tools with a stub question, so Ollama keeps a
    /// checkpoint at the end of the part every task shares.
    static func warmUpRequestBody(modelName: String, systemPrompt: String, tools: [[String: Any]]) -> [String: Any] {
        requestBody(
            modelName: modelName,
            openAIMessages: [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": warmUpUserText]
            ],
            tools: tools,
            maximumOutputTokens: 1
        )
    }

    /// OpenAI-format messages (text parts, image_url data URLs, tool_calls
    /// with JSON-string arguments, tool results with tool_call_id) → Ollama's
    /// format (plain content, base64 `images`, argument objects, `tool_name`).
    static func nativeMessages(fromOpenAIMessages openAIMessages: [[String: Any]]) -> [[String: Any]] {
        var toolNameByCallID: [String: String] = [:]
        return openAIMessages.map { openAIMessage in
            let role = (openAIMessage["role"] as? String) ?? "user"
            var nativeMessage: [String: Any] = ["role": role]
            var textPieces: [String] = []
            var base64Images: [String] = []
            if let plainText = openAIMessage["content"] as? String {
                textPieces.append(plainText)
            } else if let contentParts = openAIMessage["content"] as? [[String: Any]] {
                for contentPart in contentParts {
                    switch contentPart["type"] as? String {
                    case "text":
                        if let partText = contentPart["text"] as? String { textPieces.append(partText) }
                    case "image_url":
                        if let imageURLText = (contentPart["image_url"] as? [String: Any])?["url"] as? String,
                           let base64StartIndex = imageURLText.range(of: "base64,")?.upperBound {
                            base64Images.append(String(imageURLText[base64StartIndex...]))
                        }
                    default:
                        break
                    }
                }
            }
            nativeMessage["content"] = textPieces.joined(separator: "\n")
            if !base64Images.isEmpty { nativeMessage["images"] = base64Images }

            if role == "assistant", let openAIToolCalls = openAIMessage["tool_calls"] as? [[String: Any]], !openAIToolCalls.isEmpty {
                nativeMessage["tool_calls"] = openAIToolCalls.compactMap { openAIToolCall -> [String: Any]? in
                    guard let function = openAIToolCall["function"] as? [String: Any],
                          let functionName = function["name"] as? String else { return nil }
                    if let callID = openAIToolCall["id"] as? String { toolNameByCallID[callID] = functionName }
                    return ["function": ["name": functionName, "arguments": argumentsObject(from: function["arguments"])]]
                }
            }
            if role == "tool", let callID = openAIMessage["tool_call_id"] as? String, let toolName = toolNameByCallID[callID] {
                nativeMessage["tool_name"] = toolName
            }
            return nativeMessage
        }
    }

    /// Ollama's answer → the agent's Reply, with the assistant message in the
    /// OpenAI format (made-up call ids, arguments as JSON strings) so the next
    /// request converts it back the same way. Nil when the answer has no message.
    static func reply(fromNativeResponse nativeResponse: [String: Any], callIDPrefix: String) -> ChatCompletionsClient.Reply? {
        guard let nativeMessage = nativeResponse["message"] as? [String: Any] else { return nil }
        let textContent = (nativeMessage["content"] as? String) ?? ""
        var toolCalls: [ChatCompletionsClient.ToolCall] = []
        var openAIToolCalls: [[String: Any]] = []
        for (callIndex, nativeToolCall) in ((nativeMessage["tool_calls"] as? [[String: Any]]) ?? []).enumerated() {
            guard let function = nativeToolCall["function"] as? [String: Any],
                  let functionName = function["name"] as? String else { continue }
            let argumentsJSON = argumentsJSONString(from: function["arguments"])
            let callID = "\(callIDPrefix)_\(callIndex)"
            toolCalls.append(ChatCompletionsClient.ToolCall(callID: callID, functionName: functionName, argumentsJSON: argumentsJSON))
            openAIToolCalls.append([
                "id": callID,
                "type": "function",
                "function": ["name": functionName, "arguments": argumentsJSON]
            ])
        }
        var assistantMessage: [String: Any] = ["role": "assistant", "content": textContent]
        if !openAIToolCalls.isEmpty { assistantMessage["tool_calls"] = openAIToolCalls }
        return ChatCompletionsClient.Reply(
            assistantMessage: assistantMessage,
            textContent: textContent,
            toolCalls: toolCalls,
            promptTokens: nativeResponse["prompt_eval_count"] as? Int ?? 0,
            completionTokens: nativeResponse["eval_count"] as? Int ?? 0,
            cachedPromptTokens: 0,
            reportedCostInDollars: 0
        )
    }

    private static func argumentsObject(from rawArguments: Any?) -> Any {
        if let argumentsText = rawArguments as? String {
            guard let argumentsData = argumentsText.data(using: .utf8),
                  let parsedArguments = try? JSONSerialization.jsonObject(with: argumentsData) else { return [String: Any]() }
            return parsedArguments
        }
        return rawArguments ?? [String: Any]()
    }

    private static func argumentsJSONString(from rawArguments: Any?) -> String {
        if let argumentsText = rawArguments as? String { return argumentsText }
        guard let rawArguments, JSONSerialization.isValidJSONObject(rawArguments),
              let argumentsData = try? JSONSerialization.data(withJSONObject: rawArguments, options: [.sortedKeys]) else { return "{}" }
        return String(data: argumentsData, encoding: .utf8) ?? "{}"
    }

    /// Sends one request to Ollama's /api/chat and returns the parsed body.
    static func send(requestBody: [String: Any], openAIBaseURL: String, session: URLSession) async throws -> [String: Any] {
        guard let nativeChatURL = chatURL(fromOpenAIBaseURL: openAIBaseURL) else {
            throw NSError(domain: "OllamaAPI", code: -11, userInfo: [NSLocalizedDescriptionKey: "Invalid Ollama URL: \(openAIBaseURL)"])
        }
        var request = URLRequest(url: nativeChatURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)
        let (responseData, response) = try await session.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(statusCode),
              let responseObject = try JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            let errorBodyPreview = String(data: responseData.prefix(500), encoding: .utf8) ?? ""
            throw NSError(domain: "OllamaAPI", code: statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Ollama error (HTTP \(statusCode)): \(errorBodyPreview)"])
        }
        return responseObject
    }
}
