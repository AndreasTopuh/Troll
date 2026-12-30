//
//  OllamaNativeChatTests.swift
//  leanring-buddyTests
//
//  The local brain's translation to Ollama's /api/chat (Agent/OllamaNativeChat.swift).
//  Runs without Xcode too: scripts/dev/run_ollama_native_tests.sh
//

import Foundation
import Testing
@testable import leanring_buddy

struct OllamaNativeChatTests {
    @Test func theChatURLIsOllamasOwnEndpoint() {
        #expect(OllamaNativeChat.chatURL(fromOpenAIBaseURL: "http://127.0.0.1:11434/v1")?.absoluteString == "http://127.0.0.1:11434/api/chat")
        #expect(OllamaNativeChat.chatURL(fromOpenAIBaseURL: "http://localhost:11434/v1/")?.absoluteString == "http://localhost:11434/api/chat")
    }

    @Test func requestsCarryTheContextSizeKeepAliveAndNoThinking() {
        let requestBody = OllamaNativeChat.requestBody(modelName: "qwen3.5:4b-q4_K_M", openAIMessages: [["role": "user", "content": "hi"]], tools: [], maximumOutputTokens: 4096)
        let options = requestBody["options"] as? [String: Any]
        // 2026-12-22: without num_ctx Ollama used 4,096 tokens and cut Troll's prompt to 2,050.
        #expect(options?["num_ctx"] as? Int == 16_384)
        #expect(requestBody["keep_alive"] as? String == "30m")
        #expect(requestBody["think"] as? Bool == false)
        #expect(requestBody["stream"] as? Bool == false)
        #expect(requestBody["tools"] == nil)
    }

    @Test func screenshotsBecomeImagesAndToolCallsBecomeObjects() {
        let nativeMessages = OllamaNativeChat.nativeMessages(fromOpenAIMessages: [
            ["role": "system", "content": "You are Troll."],
            ["role": "user", "content": [
                ["type": "text", "text": "Screen 1 (100x50 px)."],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,QUJD"]]
            ]],
            ["role": "assistant", "content": "Opening it.", "tool_calls": [
                ["id": "call_1", "type": "function", "function": ["name": "open_app", "arguments": "{\"name\":\"Safari\"}"]]
            ]],
            ["role": "tool", "tool_call_id": "call_1", "content": "Opened Safari."]
        ])
        #expect(nativeMessages.count == 4)
        #expect(nativeMessages[1]["content"] as? String == "Screen 1 (100x50 px).")
        #expect(nativeMessages[1]["images"] as? [String] == ["QUJD"])
        let nativeToolCall = (nativeMessages[2]["tool_calls"] as? [[String: Any]])?.first
        let nativeFunction = nativeToolCall?["function"] as? [String: Any]
        #expect(nativeFunction?["name"] as? String == "open_app")
        #expect((nativeFunction?["arguments"] as? [String: Any])?["name"] as? String == "Safari")
        #expect(nativeMessages[3]["tool_name"] as? String == "open_app")
        #expect(nativeMessages[3]["content"] as? String == "Opened Safari.")
        #expect(nativeMessages[0]["images"] == nil)
    }

    @Test func ollamasAnswerBecomesTheAgentsReply() {
        let reply = OllamaNativeChat.reply(fromNativeResponse: [
            "message": ["role": "assistant", "content": "[careful] Opening Safari.", "tool_calls": [
                ["function": ["name": "open_app", "arguments": ["name": "Safari"]]],
                ["function": ["name": "screenshot", "arguments": [String: Any]()]]
            ]],
            "prompt_eval_count": 9888,
            "eval_count": 26
        ], callIDPrefix: "ollama_test")
        #expect(reply?.toolCalls.count == 2)
        #expect(reply?.toolCalls.first?.functionName == "open_app")
        #expect(reply?.toolCalls.first?.argumentsJSON == "{\"name\":\"Safari\"}")
        #expect(reply?.toolCalls.first?.callID == "ollama_test_0")
        #expect(reply?.toolCalls.last?.callID == "ollama_test_1")
        #expect(reply?.promptTokens == 9888)
        #expect(reply?.completionTokens == 26)
        #expect(reply?.textContent == "[careful] Opening Safari.")
        // The history copy is in the OpenAI format, so the next request converts it back.
        let historyToolCalls = reply?.assistantMessage["tool_calls"] as? [[String: Any]]
        #expect(historyToolCalls?.first?["id"] as? String == "ollama_test_0")
        #expect((historyToolCalls?.first?["function"] as? [String: Any])?["arguments"] as? String == "{\"name\":\"Safari\"}")
        #expect(OllamaNativeChat.reply(fromNativeResponse: ["error": "boom"], callIDPrefix: "x") == nil)
    }

    @Test func aRoundTripKeepsTheToolCall() {
        let reply = OllamaNativeChat.reply(fromNativeResponse: [
            "message": ["role": "assistant", "content": "", "tool_calls": [["function": ["name": "read_webpage", "arguments": ["url": "https://example.com"]]]]]
        ], callIDPrefix: "ollama_round")
        let backAgain = OllamaNativeChat.nativeMessages(fromOpenAIMessages: [reply!.assistantMessage, ["role": "tool", "tool_call_id": "ollama_round_0", "content": "HTTP 200"]])
        let function = ((backAgain[0]["tool_calls"] as? [[String: Any]])?.first?["function"]) as? [String: Any]
        #expect((function?["arguments"] as? [String: Any])?["url"] as? String == "https://example.com")
        #expect(backAgain[1]["tool_name"] as? String == "read_webpage")
        #expect(backAgain[0]["tool_calls"] != nil)
    }
}
