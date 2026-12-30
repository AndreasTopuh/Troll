//
//  OllamaAPI.swift
//  leanring-buddy
//
//  Local vision model client. Talks to Ollama running on this Mac instead of
//  the Claude cloud API, so screenshots and voice transcripts never leave the
//  machine. Exposes the same `analyzeImageStreaming` signature as ClaudeAPI so
//  CompanionManager can use either one without changing its pipeline.
//

import Foundation

/// Streams a vision chat response from a local Ollama server (`/api/chat`).
final class OllamaAPI {
    /// The Ollama model tag, e.g. "qwen2.5vl:7b". Must be a vision-capable model
    /// because every request carries screenshots.
    var model: String

    /// 127.0.0.1 (an IP address, not a hostname) is exempt from App Transport
    /// Security, so plain http works without extra Info.plist exceptions.
    private let chatEndpointURL: URL
    private let session: URLSession

    init(baseURL: String = "http://127.0.0.1:11434", model: String = "qwen3.5:4b-mlx") {
        self.chatEndpointURL = URL(string: "\(baseURL)/api/chat")!
        self.model = model

        let configuration = URLSessionConfiguration.default
        // Local models can take a while on the first request because Ollama has
        // to load several GB of weights into memory before answering.
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 600
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        self.session = URLSession(configuration: configuration)
    }

    /// Loads the model and pre-reads the system prompt in the background so
    /// the user's first real command is fast. Ollama caches the prompt it has
    /// already processed: measured 5.9s for a cold first request vs 0.5–2.3s
    /// once warm. Errors are ignored — this is only an optimization.
    func warmUp(systemPrompt: String) {
        let warmUpRequestBody: [String: Any] = [
            "model": model,
            "messages": [["role": "system", "content": systemPrompt], ["role": "user", "content": "hi"]],
            "stream": false,
            "keep_alive": "30m",
            "options": ["num_ctx": 16384, "temperature": 0.2, "num_predict": 1]
        ]
        guard let warmUpRequestBodyData = try? JSONSerialization.data(withJSONObject: warmUpRequestBody) else { return }
        var warmUpRequest = URLRequest(url: chatEndpointURL)
        warmUpRequest.httpMethod = "POST"
        warmUpRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        warmUpRequest.httpBody = warmUpRequestBodyData
        let warmUpStartTime = Date()
        session.dataTask(with: warmUpRequest) { _, response, _ in
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            print("🦙 Ollama warm-up finished (HTTP \(statusCode)) in \(String(format: "%.1f", Date().timeIntervalSince(warmUpStartTime)))s")
        }.resume()
    }

    /// Sends the screenshots + prompt to the local model and streams the reply.
    /// Calls `onTextChunk` with the accumulated text each time new text arrives.
    func analyzeImageStreaming(
        images: [(data: Data, label: String)],
        systemPrompt: String,
        conversationHistory: [(userPlaceholder: String, assistantResponse: String)] = [],
        userPrompt: String,
        onTextChunk: @MainActor @Sendable (String) -> Void
    ) async throws -> (text: String, duration: TimeInterval) {
        let requestStartTime = Date()

        var chatMessages: [[String: Any]] = [
            ["role": "system", "content": systemPrompt]
        ]

        for (userPlaceholder, assistantResponse) in conversationHistory {
            chatMessages.append(["role": "user", "content": userPlaceholder])
            chatMessages.append(["role": "assistant", "content": assistantResponse])
        }

        // Ollama takes images as a flat base64 array on the message, so the
        // per-image labels (screen number, pixel dimensions) go into the text,
        // in the same order as the images.
        var imageLabelLines: [String] = []
        for (imageIndex, image) in images.enumerated() {
            imageLabelLines.append("image \(imageIndex + 1): \(image.label)")
        }
        let currentUserMessageText = images.isEmpty
            ? userPrompt
            : (imageLabelLines + ["", userPrompt]).joined(separator: "\n")

        var currentUserMessage: [String: Any] = [
            "role": "user",
            "content": currentUserMessageText
        ]
        // Text-only requests (no screenshot) skip the slow vision step entirely.
        if !images.isEmpty {
            currentUserMessage["images"] = images.map { $0.data.base64EncodedString() }
        }
        chatMessages.append(currentUserMessage)

        let requestBody: [String: Any] = [
            "model": model,
            "messages": chatMessages,
            "stream": true,
            // Keep the model loaded between push-to-talk presses so follow-up
            // requests skip the multi-second load time.
            "keep_alive": "30m",
            // qwen3-vl "thinks" before answering by default, which made replies
            // very slow; quick answers don't need it.
            "think": false,
            "options": [
                "num_ctx": 16384,
                // Low temperature keeps click coordinates and tag formatting stable.
                "temperature": 0.2
            ]
        ]

        var request = URLRequest(url: chatEndpointURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let requestBodyData = try JSONSerialization.data(withJSONObject: requestBody)
        request.httpBody = requestBodyData
        let payloadSizeInMegabytes = Double(requestBodyData.count) / 1_048_576.0
        print("🦙 Ollama streaming request (\(model)): \(String(format: "%.1f", payloadSizeInMegabytes))MB, \(images.count) image(s)")

        let (responseByteStream, response) = try await session.bytes(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw NSError(domain: "OllamaAPI", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Invalid HTTP response from Ollama"])
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            var errorBodyLines: [String] = []
            for try await line in responseByteStream.lines {
                errorBodyLines.append(line)
            }
            let errorBody = errorBodyLines.joined(separator: "\n")
            let missingModelHint = httpResponse.statusCode == 404 ? " (run: ollama pull \(model))" : ""
            throw NSError(domain: "OllamaAPI", code: httpResponse.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "Ollama error (\(httpResponse.statusCode)): \(errorBody)\(missingModelHint)"])
        }

        // Ollama streams newline-delimited JSON: one object per line, each with
        // a `message.content` text piece, and a final object with `done: true`.
        var accumulatedResponseText = ""

        for try await line in responseByteStream.lines {
            guard let lineData = line.data(using: .utf8),
                  let streamChunk = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }

            if let streamErrorMessage = streamChunk["error"] as? String {
                throw NSError(domain: "OllamaAPI", code: -2,
                              userInfo: [NSLocalizedDescriptionKey: "Ollama stream error: \(streamErrorMessage)"])
            }

            if let messagePayload = streamChunk["message"] as? [String: Any],
               let textChunk = messagePayload["content"] as? String,
               !textChunk.isEmpty {
                accumulatedResponseText += textChunk
                let currentAccumulatedText = accumulatedResponseText
                onTextChunk(currentAccumulatedText)
            }

            if streamChunk["done"] as? Bool == true {
                break
            }
        }

        let requestDuration = Date().timeIntervalSince(requestStartTime)
        print("🦙 Ollama response in \(String(format: "%.1f", requestDuration))s")
        return (text: accumulatedResponseText, duration: requestDuration)
    }
}
