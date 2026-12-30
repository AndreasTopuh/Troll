//
//  ChatCompletionsClient.swift
//  leanring-buddy
//
//  Minimal client for the OpenAI-compatible `POST {baseURL}/chat/completions`
//  endpoint with tool calling. Both OpenRouter (cloud, e.g. Claude Sonnet) and
//  Ollama (local) speak this format, which is what makes switching the
//  agent's model a configuration change only.
//

import Foundation

final class ChatCompletionsClient {
    nonisolated struct Reply {
        /// The assistant message exactly as returned, to append to history.
        let assistantMessage: [String: Any]
        let textContent: String
        let toolCalls: [ToolCall]
        let promptTokens: Int
        let completionTokens: Int
        /// Prompt tokens served from the provider's prompt cache (billed ~10%).
        let cachedPromptTokens: Int
        /// Dollar cost reported by OpenRouter (nil for local models).
        let reportedCostInDollars: Double?
    }

    nonisolated struct ToolCall {
        let callID: String
        let functionName: String
        let argumentsJSON: String
    }

    /// From .env: TROLL_CLOUD_PROVIDERS (or PAPIN_OR_PROVIDER, defaulting to
    /// "amazon-bedrock") and TROLL_CLOUD_PROVIDER_FALLBACKS (default false so
    /// OpenRouter stays strictly on Amazon Bedrock instead of billing other pools).
    nonisolated static func resolvedProviderRouting(
        from environmentValues: [String: String]
    ) -> (order: [String], allowFallbacks: Bool) {
        func nonEmpty(_ key: String) -> String? {
            guard let raw = environmentValues[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return nil
            }
            return raw
        }

        let providersValue = nonEmpty("TROLL_CLOUD_PROVIDERS")
            ?? nonEmpty("PAPIN_OR_PROVIDER")
            ?? "amazon-bedrock"
        let providerSlugs = providersValue
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        let allowFallbacks = nonEmpty("TROLL_CLOUD_PROVIDER_FALLBACKS")?.lowercased() == "true"
        return (order: providerSlugs, allowFallbacks: allowFallbacks)
    }

    private nonisolated static let environmentProviderRouting: (order: [String], allowFallbacks: Bool) = {
        let environmentText = (try? String(contentsOf: TrollConfiguration.environmentFileURL, encoding: .utf8)) ?? ""
        return resolvedProviderRouting(from: FishAudioTTSClient.parseEnvironmentFile(environmentText))
    }()

    nonisolated static var preferredProviderSlugs: [String] { environmentProviderRouting.order }
    nonisolated static var allowsProviderFallbacks: Bool { environmentProviderRouting.allowFallbacks }

    private let baseURL: String
    private let chatCompletionsURL: URL
    private let apiKey: String?
    private let authentication: CloudAuthentication
    let modelName: String
    private let session: URLSession

    convenience init(endpoint: AgentEndpoint) {
        self.init(
            baseURL: endpoint.baseURL,
            apiKey: endpoint.apiKey,
            modelName: endpoint.modelName,
            authentication: endpoint.effectiveAuthentication
        )
    }

    init(baseURL: String, apiKey: String?, modelName: String, authentication: CloudAuthentication = .none) {
        let trimmedBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.baseURL = trimmedBase
        self.chatCompletionsURL = URL(string: "\(trimmedBase)/chat/completions")
            ?? URL(string: "https://invalid.local/chat/completions")!
        self.apiKey = apiKey
        self.authentication = authentication
        self.modelName = modelName
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 240
        configuration.urlCache = nil
        self.session = URLSession(configuration: configuration)
    }

    /// Claude models on OpenRouter support explicit prompt-cache breakpoints.
    private var supportsPromptCaching: Bool {
        chatCompletionsURL.host?.contains("openrouter.ai") == true && modelName.hasPrefix("anthropic/")
    }

    /// Marks two cache breakpoints (Anthropic allows four): the system prompt
    /// (with the tool list before it) and the newest user message. Every agent
    /// step resends the whole conversation, so the next step reads everything
    /// up to the previous step from cache instead of paying full price.
    /// Breakpoints must sit on a text content part, not on the message itself.
    nonisolated static func addingPromptCacheBreakpoints(to messages: [[String: Any]]) -> [[String: Any]] {
        var cachedMessages = messages
        let cacheControl: [String: Any] = ["type": "ephemeral"]

        func markLastTextPart(ofMessageAt messageIndex: Int) {
            if let plainText = cachedMessages[messageIndex]["content"] as? String {
                guard !plainText.isEmpty else { return }
                cachedMessages[messageIndex]["content"] = [["type": "text", "text": plainText, "cache_control": cacheControl]]
            } else if var contentParts = cachedMessages[messageIndex]["content"] as? [[String: Any]],
                      let lastTextPartIndex = contentParts.lastIndex(where: { ($0["type"] as? String) == "text" }) {
                contentParts[lastTextPartIndex]["cache_control"] = cacheControl
                cachedMessages[messageIndex]["content"] = contentParts
            }
        }

        if let systemMessageIndex = cachedMessages.firstIndex(where: { ($0["role"] as? String) == "system" }) {
            markLastTextPart(ofMessageAt: systemMessageIndex)
        }
        if let newestUserMessageIndex = cachedMessages.lastIndex(where: { ($0["role"] as? String) == "user" }) {
            markLastTextPart(ofMessageAt: newestUserMessageIndex)
        }
        return cachedMessages
    }

    func complete(messages: [[String: Any]], tools: [[String: Any]], maximumOutputTokens: Int = 1500) async throws -> Reply {
        switch authentication {
        case .awsBedrockBearer(let token, let region):
            let bedrockClient = AmazonBedrockClient(
                baseURL: baseURL,
                region: region,
                modelID: modelName,
                auth: .bearerToken(token)
            )
            return try await bedrockClient.complete(
                messages: messages,
                tools: tools,
                maximumOutputTokens: maximumOutputTokens,
                session: session
            )
        case .awsBedrockSigV4(let accessKeyID, let secretAccessKey, let sessionToken, let region):
            let bedrockClient = AmazonBedrockClient(
                baseURL: baseURL,
                region: region,
                modelID: modelName,
                auth: .sigV4(
                    accessKeyID: accessKeyID,
                    secretAccessKey: secretAccessKey,
                    sessionToken: sessionToken
                )
            )
            return try await bedrockClient.complete(
                messages: messages,
                tools: tools,
                maximumOutputTokens: maximumOutputTokens,
                session: session
            )
        case .none, .bearerToken:
            if baseURL.lowercased().contains("amazonaws.com") {
                throw AmazonBedrockError.missingCredentials
            }
        }

        // Local brain: Ollama's own /api/chat (context size + keep_alive; the
        // /v1 endpoint cut Troll's prompt to 4,096 tokens). See OllamaNativeChat.swift.
        let isLocalOllamaEndpoint = chatCompletionsURL.host == "127.0.0.1" || chatCompletionsURL.host == "localhost"
        if isLocalOllamaEndpoint {
            let nativeRequestBody = OllamaNativeChat.requestBody(
                modelName: modelName,
                openAIMessages: messages,
                tools: tools,
                maximumOutputTokens: max(maximumOutputTokens, 4096)
            )
            let nativeResponse = try await OllamaNativeChat.send(requestBody: nativeRequestBody, openAIBaseURL: baseURL, session: session)
            guard let nativeReply = OllamaNativeChat.reply(
                fromNativeResponse: nativeResponse,
                callIDPrefix: "ollama_\(UUID().uuidString.prefix(8))"
            ) else {
                throw NSError(domain: "OllamaAPI", code: -12, userInfo: [NSLocalizedDescriptionKey: "Unexpected Ollama response (no message)."])
            }
            return nativeReply
        }

        var requestBody: [String: Any] = [
            "model": modelName,
            "messages": supportsPromptCaching ? Self.addingPromptCacheBreakpoints(to: messages) : messages,
            "max_tokens": maximumOutputTokens
        ]
        if !tools.isEmpty {
            requestBody["tools"] = tools
            requestBody["tool_choice"] = "auto"
        }
        if chatCompletionsURL.host?.contains("openrouter.ai") == true {
            // Ask OpenRouter to report the real cost of each step.
            requestBody["usage"] = ["include": true]
            // Privacy: only providers that don't collect/train on prompts
            // (screenshots and file contents pass through here). Pin requests
            // to Amazon Bedrock by default (or TROLL_CLOUD_PROVIDERS / PAPIN_OR_PROVIDER).
            var providerPreferences: [String: Any] = ["data_collection": "deny"]
            if !Self.preferredProviderSlugs.isEmpty {
                providerPreferences["order"] = Self.preferredProviderSlugs
                providerPreferences["allow_fallbacks"] = Self.allowsProviderFallbacks
            }
            requestBody["provider"] = providerPreferences
        }
        var request = URLRequest(url: chatCompletionsURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        // Generic app name for OpenRouter's dashboard; no personal details.
        request.setValue("Troll", forHTTPHeaderField: "X-Title")
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        let (responseData, response) = try await session.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...299).contains(statusCode) else {
            let errorBodyPreview = String(data: responseData.prefix(500), encoding: .utf8) ?? ""
            throw NSError(domain: "ChatCompletionsClient", code: statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Model API error (HTTP \(statusCode)): \(errorBodyPreview)"])
        }

        guard let responseJSON = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let firstChoice = (responseJSON["choices"] as? [[String: Any]])?.first,
              let assistantMessage = firstChoice["message"] as? [String: Any] else {
            let bodyPreview = String(data: responseData.prefix(500), encoding: .utf8) ?? ""
            throw NSError(domain: "ChatCompletionsClient", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Unexpected model response: \(bodyPreview)"])
        }

        let toolCalls: [ToolCall] = ((assistantMessage["tool_calls"] as? [[String: Any]]) ?? []).compactMap { toolCallJSON in
            guard let callID = toolCallJSON["id"] as? String,
                  let function = toolCallJSON["function"] as? [String: Any],
                  let functionName = function["name"] as? String else { return nil }
            // OpenAI-style APIs send arguments as a JSON string; Ollama
            // sometimes sends an object — accept both.
            let argumentsJSON: String
            if let argumentsString = function["arguments"] as? String {
                argumentsJSON = argumentsString
            } else if let argumentsObject = function["arguments"],
                      let argumentsData = try? JSONSerialization.data(withJSONObject: argumentsObject) {
                argumentsJSON = String(data: argumentsData, encoding: .utf8) ?? "{}"
            } else {
                argumentsJSON = "{}"
            }
            return ToolCall(callID: callID, functionName: functionName, argumentsJSON: argumentsJSON)
        }

        let usage = responseJSON["usage"] as? [String: Any]
        if let servingProvider = responseJSON["provider"] as? String {
            // Which company actually ran the model (Anthropic, Amazon Bedrock, Google…).
            print("🏢 \(modelName) served by: \(servingProvider)")
        }
        return Reply(
            assistantMessage: assistantMessage,
            textContent: (assistantMessage["content"] as? String) ?? "",
            toolCalls: toolCalls,
            promptTokens: usage?["prompt_tokens"] as? Int ?? 0,
            completionTokens: usage?["completion_tokens"] as? Int ?? 0,
            cachedPromptTokens: (usage?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0,
            reportedCostInDollars: usage?["cost"] as? Double
        )
    }
}
