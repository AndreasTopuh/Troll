//
//  TrollSpeechAndInterruptTests.swift
//  leanring-buddyTests
//

import CoreGraphics
import Foundation
import Testing
@testable import leanring_buddy

struct TrollSpeechAndInterruptTests {
    @Test func beatsChunkingRespectsBoundsAndMergesShortTail() {
        let story = "First, I checked Dr. Smith's build report in Terminal. Everything compiled cleanly in 3.5 seconds with zero errors! Would you like me to summarize the warnings or commit the changes now?"
        let chunks = TrollSpeechBeats.chunkForSpeech(story)
        #expect(chunks.count >= 2)
        for chunk in chunks {
            let cleanWords = TrollSpeechBeats.stripVoiceTags(chunk).split(whereSeparator: \.isWhitespace).count
            #expect(cleanWords <= TrollSpeechBeats.maximumBeatWords)
        }

        let shortTailStory = "First I checked your open editor window and noticed the server started properly cleanly. Ready now."
        let mergedChunks = TrollSpeechBeats.chunkForSpeech(shortTailStory)
        #expect(mergedChunks.count == 1)
    }

    @Test func emotionTagsMatchMeaningAndStripSafely() {
        let errorBeats = TrollSpeechBeats.prepareBeats(
            for: "Maaf Pak, build-nya gagal karena ada error di baris 42 hari ini. Tenang saja, sekarang ayo kita periksa masalah itu sama-sama pelan-pelan."
        )
        #expect(errorBeats.count == 2)
        #expect(errorBeats[0].taggedText.lowercased().hasPrefix("[careful]"))
        #expect(errorBeats[1].taggedText.lowercased().hasPrefix("[reassuring]"))

        let sample = "[happy] Here is arr[i] and [the guide](https://example.com). [POINT:10,20:ok] [thoughtful] Let's inspect [The PDF]."
        let stripped = TrollSpeechBeats.stripVoiceTags(sample)
        #expect(stripped.contains("arr[i]"))
        #expect(stripped.contains("[the guide](https://example.com)"))
        #expect(stripped.contains("[POINT:10,20:ok]"))
        #expect(stripped.contains("[The PDF]"))
        #expect(!stripped.contains("[happy]") && !stripped.contains("[thoughtful]"))
    }

    @Test func bargeInSuppressesSpeakerEchoAndDetectsRealInterrupts() {
        let spoken = "Baik Pak, saya sedang membuka Xcode dan memeriksa pengaturan build sekarang"

        // Pure speaker echo must be ignored
        #expect(
            WakePhraseMatcher.classifyBargeIn(
                heardTranscript: "membuka Xcode dan memeriksa",
                ignoringSpokenText: spoken,
                isOnHeadphones: false
            ) == .none
        )

        // Fresh stop commands pause/stop immediately without listening
        #expect(
            WakePhraseMatcher.classifyBargeIn(
                heardTranscript: "berhenti",
                ignoringSpokenText: spoken,
                isOnHeadphones: false
            ) == .stopOnly
        )
        #expect(
            WakePhraseMatcher.classifyBargeIn(
                heardTranscript: "stop",
                ignoringSpokenText: "",
                isOnHeadphones: false
            ) == .stopOnly
        )

        // Addressing Troll or saying wait/tunggu interrupts and starts listening
        #expect(
            WakePhraseMatcher.classifyBargeIn(
                heardTranscript: "troll",
                ignoringSpokenText: spoken,
                isOnHeadphones: false
            ) == .interruptAndListen
        )
        #expect(
            WakePhraseMatcher.classifyBargeIn(
                heardTranscript: "tunggu dulu",
                ignoringSpokenText: spoken,
                isOnHeadphones: false
            ) == .interruptAndListen
        )
        #expect(
            WakePhraseMatcher.classifyBargeIn(
                heardTranscript: "hey troll buka safari aja",
                ignoringSpokenText: spoken,
                isOnHeadphones: false
            ) == .interruptAndListen
        )

        // On headphones there is no speaker echo, so speaking >= 2 fresh words interrupts
        #expect(
            WakePhraseMatcher.classifyBargeIn(
                heardTranscript: "ganti ke chrome",
                ignoringSpokenText: "membuka chrome sekarang",
                isOnHeadphones: true
            ) == .interruptAndListen
        )
    }

    @Test func cloudAndLocalConfigUsesExpectedModelsAndAmazonBedrockByDefault() {
        let defaults = TrollConfiguration.make(from: [:])
        #expect(defaults.cloudAgentEndpoint.modelName == "anthropic/claude-sonnet-4.6")
        #expect(defaults.cloudFastEndpoint.modelName == "anthropic/claude-haiku-4.5")
        #expect(defaults.quickModelName == "qwen3.5:4b-mlx")
        #expect(defaults.localAgentEndpoint.modelName == "qwen3.5:4b-mlx")

        let fromEnvAliases = TrollConfiguration.make(from: [
            "MODEL": "anthropic/claude-sonnet-4.6",
            "MODEL_FAST": "anthropic/claude-haiku-4.5",
            "TROLL_AGENT_MODEL": "qwen3.5:4b-mlx"
        ])
        #expect(fromEnvAliases.cloudAgentEndpoint.modelName == "anthropic/claude-sonnet-4.6")
        #expect(fromEnvAliases.cloudFastEndpoint.modelName == "anthropic/claude-haiku-4.5")
        #expect(fromEnvAliases.quickModelName == "qwen3.5:4b-mlx")
        #expect(fromEnvAliases.localAgentEndpoint.modelName == "qwen3.5:4b-mlx")

        let defaultRouting = ChatCompletionsClient.resolvedProviderRouting(from: [:])
        #expect(defaultRouting.order == ["amazon-bedrock"])
        #expect(defaultRouting.allowFallbacks == false)

        let legacyRouting = ChatCompletionsClient.resolvedProviderRouting(from: [
            "PAPIN_OR_PROVIDER": "amazon-bedrock"
        ])
        #expect(legacyRouting.order == ["amazon-bedrock"])
        #expect(legacyRouting.allowFallbacks == false)

        let explicitRouting = ChatCompletionsClient.resolvedProviderRouting(from: [
            "TROLL_CLOUD_PROVIDERS": "Amazon-Bedrock, Anthropic",
            "TROLL_CLOUD_PROVIDER_FALLBACKS": "true"
        ])
        #expect(explicitRouting.order == ["amazon-bedrock", "anthropic"])
        #expect(explicitRouting.allowFallbacks == true)
    }

    @Test func directAmazonBedrockConfigAndSigV4AndConverseTranslationWork() throws {
        // 1. Bedrock configuration routing & OpenRouter -> Bedrock inference profile mapping.
        let sigV4Config = TrollConfiguration.make(from: [
            "PROVIDER": "amazon",
            "MODEL": "anthropic/claude-sonnet-4.6",
            "MODEL_FAST": "anthropic/claude-haiku-4.5",
            "AWS_REGION": "us-east-1",
            "AWS_ACCESS_KEY_ID": "AKIAIOSFODNN7EXAMPLE",
            "AWS_SECRET_ACCESS_KEY": "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"
        ])
        #expect(sigV4Config.cloudAgentEndpoint.baseURL == "https://bedrock-runtime.us-east-1.amazonaws.com")
        #expect(sigV4Config.cloudAgentEndpoint.modelName == "global.anthropic.claude-sonnet-4-6")
        #expect(sigV4Config.cloudFastEndpoint.modelName == "global.anthropic.claude-haiku-4-5-20251001-v1:0")
        #expect(sigV4Config.cloudAgentEndpoint.isBedrock == true)
        #expect(sigV4Config.cloudAgentEndpoint.hasCloudCredentials == true)

        let bearerConfig = TrollConfiguration.make(from: [
            "PROVIDER": "amazon",
            "BEDROCK_REGION": "us-west-2",
            "AWS_BEARER_TOKEN_BEDROCK": "bedrock-token-example"
        ])
        #expect(bearerConfig.cloudAgentEndpoint.baseURL == "https://bedrock-runtime.us-west-2.amazonaws.com")
        #expect(bearerConfig.cloudAgentEndpoint.isBedrock == true)
        #expect(bearerConfig.cloudAgentEndpoint.hasCloudCredentials == true)

        let missingCredsConfig = TrollConfiguration.make(from: [
            "PROVIDER": "bedrock"
        ])
        #expect(missingCredsConfig.cloudAgentEndpoint.isBedrock == true)
        #expect(missingCredsConfig.cloudAgentEndpoint.hasCloudCredentials == false)

        let openRouterPreserved = TrollConfiguration.make(from: [
            "PROVIDER": "openrouter",
            "PAPIN_OR_PROVIDER": "amazon-bedrock",
            "OPENROUTER_API_KEY": "sk-or-v1-example",
            "MODEL": "anthropic/claude-sonnet-4.6",
            "MODEL_FAST": "anthropic/claude-haiku-4.5"
        ])
        #expect(openRouterPreserved.cloudAgentEndpoint.baseURL == "https://openrouter.ai/api/v1")
        #expect(openRouterPreserved.cloudAgentEndpoint.isBedrock == false)
        #expect(openRouterPreserved.cloudAgentEndpoint.hasCloudCredentials == true)
        #expect(openRouterPreserved.cloudAgentEndpoint.modelName == "anthropic/claude-sonnet-4.6")

        let awsCredsOverrideLegacyOpenRouter = TrollConfiguration.make(from: [
            "PROVIDER": "openrouter",
            "PAPIN_OR_PROVIDER": "amazon-bedrock",
            "OPENROUTER_API_KEY": "sk-or-v1-example",
            "AWS_ACCESS_KEY_ID": "AKIAIOSFODNN7EXAMPLE",
            "AWS_SECRET_ACCESS_KEY": "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            "AWS_BEARER_TOKEN_BEDROCK": "bedrock-token-example",
            "MODEL": "anthropic/claude-sonnet-4.6",
            "MODEL_FAST": "anthropic/claude-haiku-4.5"
        ])
        #expect(awsCredsOverrideLegacyOpenRouter.cloudAgentEndpoint.isBedrock == true)
        #expect(awsCredsOverrideLegacyOpenRouter.cloudAgentEndpoint.hasCloudCredentials == true)
        #expect(awsCredsOverrideLegacyOpenRouter.cloudAgentEndpoint.modelName == "global.anthropic.claude-sonnet-4-6")
        #expect(awsCredsOverrideLegacyOpenRouter.cloudFastEndpoint.modelName == "global.anthropic.claude-haiku-4-5-20251001-v1:0")

        // 2. AWS SigV4 signature matches botocore's exact canonical request + signature for v1:0 model IDs.
        let client = AmazonBedrockClient(
            baseURL: "https://bedrock-runtime.us-east-1.amazonaws.com",
            region: "us-east-1",
            modelID: "global.anthropic.claude-haiku-4-5-20251001-v1:0",
            auth: .sigV4(
                accessKeyID: "AKIAIOSFODNN7EXAMPLE",
                secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
                sessionToken: nil
            )
        )
        let url = try client.converseURL()
        #expect(url.absoluteString == "https://bedrock-runtime.us-east-1.amazonaws.com/model/global.anthropic.claude-haiku-4-5-20251001-v1%3A0/converse")
        let bodyData = #"{"messages": [{"role": "user", "content": [{"text": "hi"}]}]}"#.data(using: .utf8)!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = bodyData
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime]
        let fixedDate = try #require(dateFormatter.date(from: "2026-11-15T02:51:00Z"))
        AmazonBedrockClient.signSigV4Request(
            &request,
            bodyData: bodyData,
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region: "us-east-1",
            service: "bedrock",
            date: fixedDate
        )
        #expect(
            request.value(forHTTPHeaderField: "Authorization") ==
            "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20261115/us-east-1/bedrock/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=8948ec6cfee73b0194a1eff293701a3b0cba1515c3190c5b613019ab0e969155"
        )

        // 3. Converse payload merges consecutive tool results + user screenshot and avoids cachePoint right after non-text blocks.
        let sampleImageBase64 = Data([0xFF, 0xD8, 0xFF]).base64EncodedString()
        let converseBody = try AmazonBedrockClient.buildConverseRequestBody(
            messages: [
                ["role": "system", "content": "You are Troll."],
                ["role": "user", "content": "Check Screen 1."],
                [
                    "role": "assistant",
                    "content": "Checking now, sir.",
                    "tool_calls": [
                        ["id": "tooluse_1", "type": "function", "function": ["name": "list_windows", "arguments": "{}"]],
                        ["id": "tooluse_2", "type": "function", "function": ["name": "screenshot", "arguments": "{\"screen\":1}"]]
                    ]
                ],
                ["role": "tool", "tool_call_id": "tooluse_1", "content": "Chrome on Screen 1"],
                ["role": "tool", "tool_call_id": "tooluse_2", "content": "Took screenshot"],
                ["role": "user", "content": [
                    ["type": "text", "text": "Screen 1 (1920x1080 px)."],
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(sampleImageBase64)"]]
                ]]
            ],
            tools: [
                ["type": "function", "function": ["name": "screenshot", "description": "Take a screenshot", "parameters": ["type": "object", "properties": ["screen": ["type": "integer"]]]]]
            ],
            maximumOutputTokens: 1500
        )
        let convertedMessages = try #require(converseBody["messages"] as? [[String: Any]])
        #expect(convertedMessages.count == 3)
        #expect(convertedMessages[0]["role"] as? String == "user")
        #expect(convertedMessages[1]["role"] as? String == "assistant")
        #expect(convertedMessages[2]["role"] as? String == "user")
        let lastUserBlocks = try #require(convertedMessages[2]["content"] as? [[String: Any]])
        #expect(lastUserBlocks.count == 5) // toolResult_1, toolResult_2, text, cachePoint (right after text!), image
        #expect(lastUserBlocks[3]["cachePoint"] != nil)
        #expect(lastUserBlocks[4]["image"] != nil)

        // 4. Bedrock Converse response parses toolUse and usage metrics cleanly.
        let fakeResponse = #"""
        {
          "output": {
            "message": {
              "role": "assistant",
              "content": [
                { "text": "Opening Chrome now, sir." },
                { "toolUse": { "toolUseId": "tooluse_abc", "name": "click", "input": { "x": 120, "y": 240 } } }
              ]
            }
          },
          "stopReason": "tool_use",
          "usage": { "inputTokens": 200, "outputTokens": 40, "cacheReadInputTokens": 800, "cacheWriteInputTokens": 0 }
        }
        """#.data(using: .utf8)!
        let reply = try AmazonBedrockClient.parseConverseResponse(fakeResponse)
        #expect(reply.textContent == "Opening Chrome now, sir.")
        #expect(reply.toolCalls.count == 1)
        #expect(reply.toolCalls[0].callID == "tooluse_abc")
        #expect(reply.toolCalls[0].functionName == "click")
        #expect(reply.promptTokens == 1000)
        #expect(reply.cachedPromptTokens == 800)
        #expect(reply.completionTokens == 40)

        // 5. Spend tracker recognizes Bedrock inference profile IDs.
        let estimated = TrollSpendTracker.estimatedCostInDollars(
            modelName: "global.anthropic.claude-haiku-4-5-20251001-v1:0",
            promptTokens: 1_000,
            cachedPromptTokens: 0,
            completionTokens: 500
        )
        #expect(estimated != nil && estimated! > 0)
    }

    @Test func realtimeSetupOmitsGoogleSearchAndPrioritizesGemini38Live() {
        let setupPayload = TrollRealtimeVoiceSession.buildSetupPayload(
            modelName: "models/gemini-3.8-live",
            systemInstructionText: "Speech-to-speech only.",
            toolDeclarations: [["name": "do_task"]],
            sessionResumptionHandle: "resume-123"
        )
        let setup = setupPayload["setup"] as? [String: Any]
        #expect((setup?["model"] as? String) == "models/gemini-3.8-live")

        let tools = setup?["tools"] as? [[String: Any]] ?? []
        #expect(tools.count == 1)
        #expect(tools.first?["functionDeclarations"] != nil)
        #expect(!tools.contains(where: { $0["googleSearch"] != nil }))

        let resumption = setup?["sessionResumption"] as? [String: Any]
        #expect((resumption?["handle"] as? String) == "resume-123")

        let emptyToolsSetup = TrollRealtimeVoiceSession.buildSetupPayload(
            modelName: "models/gemini-3.8-live",
            systemInstructionText: "Speech only.",
            toolDeclarations: [],
            sessionResumptionHandle: nil
        )["setup"] as? [String: Any]
        #expect(emptyToolsSetup?["tools"] == nil)

        let freshLaunchAttempts = TrollRealtimeVoiceSession.orderedConnectionAttempts(
            keyCount: 2,
            preferredModelName: nil
        )
        #expect(freshLaunchAttempts.count == 4)
        #expect(freshLaunchAttempts[0].modelName == "models/gemini-3.8-live")
        #expect(freshLaunchAttempts[0].apiKeyIndex == 0)
        #expect(freshLaunchAttempts[1].modelName == "models/gemini-3.8-live")
        #expect(freshLaunchAttempts[1].apiKeyIndex == 1)
        #expect(freshLaunchAttempts[2].modelName == "models/gemini-2.5-flash-native-audio-latest")

        let fallbackCachedAttempts = TrollRealtimeVoiceSession.orderedConnectionAttempts(
            keyCount: 2,
            preferredModelName: "models/gemini-2.5-flash-native-audio-latest"
        )
        #expect(fallbackCachedAttempts[0].modelName == "models/gemini-2.5-flash-native-audio-latest")
        #expect(fallbackCachedAttempts[2].modelName == "models/gemini-3.8-live")
    }

    @Test func languagePolicyEnforcesEnglishRepliesAndSetupLanguageCodes() {
        #expect(TrollLanguagePolicy.enforceEnglishOnlyReplies == true)
        #expect(TrollLanguagePolicy.shouldReplyInIndonesian(detectedLanguageCode: "id") == false)
        #expect(TrollLanguagePolicy.shouldReplyInIndonesian(detectedLanguageCode: "en") == false)
        #expect(TrollLanguagePolicy.shouldReplyInIndonesian(detectedLanguageCode: nil) == false)
        #expect(TrollLanguagePolicy.shouldReplyInIndonesian(detectedLanguageCode: "id", englishOnly: false) == true)

        let payload = TrollRealtimeVoiceSession.buildSetupPayload(
            modelName: "models/gemini-3.8-live",
            systemInstructionText: "Always reply strictly in English.",
            toolDeclarations: [],
            sessionResumptionHandle: nil
        )
        let setup = payload["setup"] as? [String: Any]
        let transcription = setup?["inputAudioTranscription"] as? [String: Any]
        let languageCodes = transcription?["languageCodes"] as? [String]
        #expect(languageCodes == ["en-US", "id-ID"])
    }

    @Test func multiMouseOverlayMapsDisplaysIndependentlyAndRestoresUserCursor() {
        let primaryFrame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondaryLeftFrame = CGRect(x: -1920, y: 0, width: 1920, height: 1080)

        let primaryHit = TrollControlOverlay.overlayLocalPoint(
            forEventLocation: CGPoint(x: 200, y: 150),
            screenFrame: primaryFrame,
            primaryScreenHeight: primaryFrame.height
        )
        #expect(primaryHit == CGPoint(x: 200, y: 150))
        #expect(
            TrollControlOverlay.overlayLocalPoint(
                forEventLocation: CGPoint(x: 200, y: 150),
                screenFrame: secondaryLeftFrame,
                primaryScreenHeight: primaryFrame.height
            ) == nil
        )

        let secondaryHit = TrollControlOverlay.overlayLocalPoint(
            forEventLocation: CGPoint(x: -500, y: -100),
            screenFrame: secondaryLeftFrame,
            primaryScreenHeight: primaryFrame.height
        )
        #expect(secondaryHit == CGPoint(x: 1420, y: 80))
        #expect(
            TrollControlOverlay.overlayLocalPoint(
                forEventLocation: CGPoint(x: -500, y: -100),
                screenFrame: primaryFrame,
                primaryScreenHeight: primaryFrame.height
            ) == nil
        )

        let saved = CGPoint(x: 100, y: 200)
        let target = CGPoint(x: 500, y: 500)
        #expect(ComputerActionExecutor.shouldRestoreUserCursor(savedLocation: nil, targetLocation: target) == false)
        #expect(ComputerActionExecutor.shouldRestoreUserCursor(savedLocation: CGPoint(x: 501, y: 502), targetLocation: target) == false)
        #expect(ComputerActionExecutor.shouldRestoreUserCursor(savedLocation: saved, targetLocation: target) == true)

        #expect(
            ComputerActionExecutor.restoredUserCursorLocation(
                savedUserLocation: saved,
                expectedActionLocation: target,
                currentCursorLocation: target
            ) == saved
        )
        #expect(
            ComputerActionExecutor.restoredUserCursorLocation(
                savedUserLocation: saved,
                expectedActionLocation: target,
                currentCursorLocation: CGPoint(x: 512, y: 492)
            ) == CGPoint(x: 112, y: 192)
        )
        #expect(
            ComputerActionExecutor.restoredUserCursorLocation(
                savedUserLocation: saved,
                expectedActionLocation: target,
                currentCursorLocation: CGPoint(x: 700, y: 500)
            ) == nil
        )
    }

    @Test func realtimeLocalModeRoutesToolsToLocalOllamaAndSupportsRealtimeVoice() {
        #expect(TrollBrainMode.realtime.usesRealtimeVoice == true)
        #expect(TrollBrainMode.realtime.usesLocalToolAgent == false)
        #expect(TrollBrainMode.realtimeLocal.usesRealtimeVoice == true)
        #expect(TrollBrainMode.realtimeLocal.usesLocalToolAgent == true)
        #expect(TrollBrainMode.cloud.usesRealtimeVoice == false)
        #expect(TrollBrainMode.local.usesLocalToolAgent == true)

        let config = TrollConfiguration.current
        let localMulti = TrollRealtimeToolRouting.endpoint(
            for: .realtimeLocal,
            requiresMultiStep: true,
            configuration: config
        )
        let localFast = TrollRealtimeToolRouting.endpoint(
            for: .realtimeLocal,
            requiresMultiStep: false,
            configuration: config
        )
        let cloudMulti = TrollRealtimeToolRouting.endpoint(
            for: .realtime,
            requiresMultiStep: true,
            configuration: config
        )
        let cloudFast = TrollRealtimeToolRouting.endpoint(
            for: .realtime,
            requiresMultiStep: false,
            configuration: config
        )
        #expect(localMulti.modelName == config.localAgentEndpoint.modelName)
        #expect(localFast.modelName == config.localAgentEndpoint.modelName)
        #expect(cloudMulti.modelName == config.cloudAgentEndpoint.modelName)
        #expect(cloudFast.modelName == config.cloudFastEndpoint.modelName)
    }

    @Test func realtimeTaskDispatchRejectsDuplicateWithinWindowAndReplacesOnCorrection() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "Open WhatsApp",
                activeTask: nil,
                now: t0
            ) == .startNew
        )

        let active = RealtimeTaskDispatchDecision.ActiveTaskSnapshot(
            description: "Open WhatsApp",
            startedAt: t0
        )
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "  open   whatsapp ",
                activeTask: active,
                now: t0.addingTimeInterval(2.0)
            ) == .rejectDuplicate
        )
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "open whatsapp",
                activeTask: active,
                now: t0.addingTimeInterval(6.0)
            ) == .replaceRunning
        )
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "Click the red cancel button instead",
                activeTask: active,
                now: t0.addingTimeInterval(1.0)
            ) == .replaceRunning
        )
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "Open WhatsApp",
                replaceRequested: true,
                activeTask: active,
                now: t0.addingTimeInterval(1.0)
            ) == .replaceRunning
        )
    }

    @Test func dailyMemoryExtractsRecentTaskSummariesWithFilePaths() {
        let sampleJournal = """
        # Troll — 2026-11-13

        ## 09:00 ✅ Check weather
        - Result: Sunny, 29C in Kuala Lumpur.
        - Steps (1):
          - fetch_url(https://wttr.in)
        - Took 2s with qwen3.5:4b-mlx

        ## 14:15 ✅ Find Planning Notes doc
        - Result: Found the review document inside your project folder.
        - Steps (2):
          - find_files(Planning) -> /Sample/Project/Planning-Notes.docx
          - read_file(/Sample/Project/Planning-Notes.docx)
        - Took 11s with qwen3.5:4b-mlx

        ## 14:30 ⚠️ Send message
        - Result: Cancelled before sending.
        - Steps (0):
          - (no tools used)
        - Took 4s with claude-sonnet-4-6

        ## 📝 Daily summary
        Worked on Planning Notes doc.
        """

        let recent = TrollDailyMemory.recentTaskSummariesForHistory(fromJournalText: sampleJournal, limit: 2)
        #expect(recent.count == 2)
        #expect(recent[0].userTranscript == "Find Planning Notes doc")
        #expect(recent[0].assistantResponse.contains("/Sample/Project/Planning-Notes.docx"))
        #expect(recent[1].userTranscript == "Send message")
        #expect(!recent.contains(where: { $0.userTranscript.contains("Daily summary") }))
    }

    @Test func realtimeSetupIncludesCustomVocabularyAndSmartMode() {
        let setup = TrollRealtimeVoiceSession.buildSetupPayload(
            modelName: TrollRealtimeVoiceSession.modelCandidates[0],
            systemInstructionText: "Be concise.",
            toolDeclarations: [],
            sessionResumptionHandle: nil
        )
        let innerSetup = setup["setup"] as? [String: Any]
        let transcription = innerSetup?["inputAudioTranscription"] as? [String: Any]
        let langCodes = transcription?["languageCodes"] as? [String] ?? []
        let mode = transcription?["mode"] as? String
        let vocab = transcription?["customVocabulary"] as? [String] ?? []

        #expect(langCodes == ["en-US", "id-ID"])
        #expect(mode == "SMART")
        #expect(vocab.contains("Antigravity"))
        #expect(vocab.contains("backend"))
        #expect(vocab.contains("Qwen"))
    }

    @Test func wakePhraseDetectorRecognizesWakeUpTrollAndHiTrollWithoutFalsePositives() {
        #expect(WakePhraseMatcher.containsWakePhrase("Wake up Troll") == true)
        #expect(WakePhraseMatcher.containsWakePhrase("wake up, troll!") == true)
        #expect(WakePhraseMatcher.containsWakePhrase("wake-up troll") == true)
        #expect(WakePhraseMatcher.containsWakePhrase("wake troll") == true)
        #expect(WakePhraseMatcher.containsWakePhrase("weak up troll") == true)
        #expect(WakePhraseMatcher.containsWakePhrase("Troll, wake up") == true)
        #expect(WakePhraseMatcher.containsWakePhrase("Hi Troll") == true)
        #expect(WakePhraseMatcher.containsWakePhrase("hey trol") == true)

        #expect(WakePhraseMatcher.containsWakePhrase("wake up tomorrow") == false)
        #expect(WakePhraseMatcher.containsWakePhrase("troll is funny") == false)
        #expect(WakePhraseMatcher.containsWakePhrase("time to wake up") == false)

        #expect(
            WakePhraseMatcher.classifyBargeIn(
                heardTranscript: "wake up troll",
                ignoringSpokenText: "Done, sir.",
                isOnHeadphones: false
            ) == .interruptAndListen
        )
    }

    @MainActor @Test func realtimeTaskDispatchAllowsParallelWhenRequestedAndKeepsReplaceAndDuplicateRules() {
        let t0 = Date(timeIntervalSince1970: 2_000)
        let active = RealtimeTaskDispatchDecision.ActiveTaskSnapshot(
            description: "Move Chrome to screen 1",
            startedAt: t0
        )

        // Independent parallel task starts alongside existing work.
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "Check what localhost servers are running",
                allowParallel: true,
                activeTask: active,
                now: t0.addingTimeInterval(0.05)
            ) == .startParallel
        )

        // Duplicate suppression still blocks identical requests inside the duplicate window even with allowParallel.
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "  move   chrome to screen 1 ",
                allowParallel: true,
                activeTask: active,
                now: t0.addingTimeInterval(1.0)
            ) == .rejectDuplicate
        )

        // Explicit replace_current still cancels/replaces even if allowParallel was also set.
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "Move Safari instead",
                replaceRequested: true,
                allowParallel: true,
                activeTask: active,
                now: t0.addingTimeInterval(1.0)
            ) == .replaceRunning
        )

        // Non-parallel follow-up preserves replacement semantics.
        #expect(
            RealtimeTaskDispatchDecision.decide(
                newTask: "Click the red cancel button instead",
                allowParallel: false,
                activeTask: active,
                now: t0.addingTimeInterval(1.0)
            ) == .replaceRunning
        )
    }

    @MainActor @Test func windowManagerScreenMatchingHandlesSpacesAndOverhangs() {
        let displays = [
            CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            CGRect(x: 0, y: 0, width: 1512, height: 982)
        ]

        // Center inside screen 1 vs screen 2.
        #expect(TrollWindowManager.screenNumber(containing: CGRect(x: -1500, y: 80, width: 1200, height: 800), fullScreenFrames: displays) == 1)
        #expect(TrollWindowManager.screenNumber(containing: CGRect(x: 50, y: 80, width: 1200, height: 800), fullScreenFrames: displays) == 2)

        // Window overhanging past the left bezel (center at -1950 is outside, yet 150px overlaps screen 1).
        #expect(TrollWindowManager.screenNumber(containing: CGRect(x: -2050, y: 50, width: 200, height: 600), fullScreenFrames: displays) == 1)

        // Genuine off-Space / Stage Manager window bounds (like X=2900 observed in live macOS probe) stays nil.
        #expect(TrollWindowManager.screenNumber(containing: CGRect(x: 2900, y: 80, width: 1200, height: 800), fullScreenFrames: displays) == nil)

        let offSpaceFullScreenWindow = TrollWindowManager.WindowDescription(
            applicationName: "Google Chrome",
            windowTitle: "Work Tabs",
            screenNumber: nil,
            frameInTopLeftCoordinates: CGRect(x: 2900, y: 80, width: 1200, height: 800),
            isMinimized: false,
            isFullScreen: true,
            isOnCurrentSpace: false,
            processIdentifier: 17347
        )
        let formattedLine = TrollWindowManager.formattedWindowLine(offSpaceFullScreenWindow)
        #expect(formattedLine.contains("Google Chrome"))
        #expect(formattedLine.contains("other Space"))
        #expect(formattedLine.contains("fullscreen"))
        #expect(formattedLine.contains("other Space / Stage Manager"))

        #expect(TrollWindowManager.appleScriptBoundsList(for: CGRect(x: 10, y: 25, width: 800, height: 600)) == [10, 25, 810, 625])
        #expect(TrollWindowManager.candidateNormalizedAppNames(for: "Chrome").contains("googlechrome"))
        #expect(TrollWindowManager.candidateNormalizedAppNames(for: "VS Code").contains("code"))
    }

    @MainActor @Test func windowManagerMergesOffSpaceCGWindowsWithoutDuplicatingAXWindows() {
        let currentAX = TrollWindowManager.WindowDescription(
            applicationName: "Google Chrome",
            windowTitle: "Docs Tab",
            screenNumber: 2,
            frameInTopLeftCoordinates: CGRect(x: 0, y: 25, width: 1000, height: 700),
            isMinimized: false,
            isFullScreen: false,
            isOnCurrentSpace: true,
            processIdentifier: 500
        )
        let duplicateCG = TrollWindowManager.WindowDescription(
            applicationName: "Google Chrome",
            windowTitle: "",
            screenNumber: 2,
            frameInTopLeftCoordinates: CGRect(x: 2, y: 26, width: 1000, height: 700),
            isMinimized: false,
            isFullScreen: false,
            isOnCurrentSpace: true,
            processIdentifier: 500
        )
        let offSpaceCG = TrollWindowManager.WindowDescription(
            applicationName: "Google Chrome",
            windowTitle: "Hidden Research",
            screenNumber: nil,
            frameInTopLeftCoordinates: CGRect(x: 2900, y: 50, width: 1200, height: 800),
            isMinimized: false,
            isFullScreen: false,
            isOnCurrentSpace: false,
            processIdentifier: 500
        )

        let merged = TrollWindowManager.mergeWindowDescriptions(
            axWindows: [currentAX],
            cgSupplementaryWindows: [duplicateCG, offSpaceCG]
        )
        #expect(merged.count == 2)
        #expect(merged[0].windowTitle == "Docs Tab")
        #expect(merged[1].windowTitle == "Hidden Research")
        #expect(merged[1].isOnCurrentSpace == false)
        #expect(merged[1].screenNumber == nil)
    }

    @MainActor @Test func browserTabFilteringAndMatchingFindsHiddenTabsAcrossWindows() {
        let tabs = [
            TrollWindowManager.BrowserTabEntry(
                browserName: "Google Chrome",
                windowIndex: 1,
                tabIndex: 1,
                isActive: true,
                title: "GitHub PR",
                url: "https://github.com/org/repo/pull/1",
                screenNumber: 2
            ),
            TrollWindowManager.BrowserTabEntry(
                browserName: "Google Chrome",
                windowIndex: 1,
                tabIndex: 2,
                isActive: false,
                title: "OpenAI API Billing",
                url: "https://platform.openai.com/billing",
                screenNumber: 2
            ),
            TrollWindowManager.BrowserTabEntry(
                browserName: "Google Chrome",
                windowIndex: 2,
                tabIndex: 3,
                isActive: false,
                title: "Localhost Dashboard",
                url: "http://localhost:3000/dashboard",
                screenNumber: 1
            )
        ]

        let localhostOnly = TrollWindowManager.filteredBrowserTabs(tabs, query: "localhost:3000")
        #expect(localhostOnly.count == 1)
        #expect(localhostOnly[0].title == "Localhost Dashboard")

        let matchedByQuery = TrollWindowManager.matchingBrowserTab(in: tabs, query: "billing", windowIndex: nil, tabIndex: nil)
        #expect(matchedByQuery?.windowIndex == 1)
        #expect(matchedByQuery?.tabIndex == 2)

        let matchedByIndex = TrollWindowManager.matchingBrowserTab(in: tabs, query: nil, windowIndex: 2, tabIndex: 3)
        #expect(matchedByIndex?.title == "Localhost Dashboard")
    }

    @MainActor @Test func activeTaskRegistryAndActivityFilteringTrackConcurrentWork() {
        TrollActiveTaskRegistry.shared.clearAll()
        defer { TrollActiveTaskRegistry.shared.clearAll() }

        TrollActiveTaskRegistry.shared.register(callID: "call-1", description: "Move Chrome to screen 1", initialStatus: "Moving Chrome…")
        TrollActiveTaskRegistry.shared.register(callID: "call-2", description: "Check running servers", initialStatus: "Checking ports…")
        TrollActiveTaskRegistry.shared.updateStatus(callID: "call-1", statusText: "Verified on screen 1")

        #expect(TrollActiveTaskRegistry.shared.entriesByCallID.count == 2)
        #expect(TrollActiveTaskRegistry.shared.insertionOrder == ["call-1", "call-2"])
        let summary = TrollActiveTaskRegistry.shared.formattedSummary()
        #expect(summary.contains("Move Chrome to screen 1"))
        #expect(summary.contains("Verified on screen 1"))
        #expect(summary.contains("Check running servers"))

        TrollActiveTaskRegistry.shared.remove(callID: "call-1")
        #expect(TrollActiveTaskRegistry.shared.latestActiveEntry?.callID == "call-2")

        let filtered = TrollSystemTools.filterActivityLines(
            ["Google Chrome — \"Docs\" — screen 2", "node 4512 *:3000"],
            query: "3000"
        )
        #expect(filtered == ["node 4512 *:3000"])
    }

    @MainActor @Test func agentToolBatchRunsParallelToolsConcurrentlyPreservesOrderAndSerializesGUI() async {
        #expect(TrollAgent.isParallelSafeTool("list_running"))
        #expect(TrollAgent.isParallelSafeTool("list_browser_tabs"))
        #expect(TrollAgent.isParallelSafeTool("list_windows"))
        #expect(TrollAgent.isParallelSafeTool("screenshot"))
        #expect(TrollAgent.isParallelSafeTool("read_browser_tab"))
        #expect(!TrollAgent.requiresExclusiveGUILock(toolName: "read_browser_tab"))
        #expect(TrollAgent.toolDefinitions.contains { toolDefinition in
            ((toolDefinition["function"] as? [String: Any])?["name"] as? String) == "read_browser_tab"
        })
        #expect(!TrollAgent.isParallelSafeTool("click"))

        #expect(TrollAgent.requiresExclusiveGUILock(toolName: "move_window"))
        #expect(TrollAgent.requiresExclusiveGUILock(toolName: "switch_browser_tab"))
        #expect(!TrollAgent.requiresExclusiveGUILock(toolName: "list_running"))

        let screenMessage = TrollAgent.screenshotUserMessage(
            jpegData: Data([0xFF, 0xD8]),
            pixelSize: CGSize(width: 1920, height: 1080),
            screenNumber: 2
        )
        let parts = screenMessage["content"] as? [[String: Any]]
        let label = parts?.first?["text"] as? String ?? ""
        #expect(label.contains("Screen 2 (1920x1080 px)"))

        @MainActor
        final class Recorder {
            var activeCount = 0
            var maxActiveCount = 0
        }

        let agent = TrollAgent(
            agentEndpoint: AgentEndpoint(
                baseURL: "http://127.0.0.1:11434/v1",
                modelName: "test",
                apiKey: nil,
                maximumSteps: 5
            )
        )
        let callbacks = TrollAgent.Callbacks(
            reportStatus: { _ in },
            askPermission: { _ in false },
            narrate: { _ in },
            pointerMoved: { _ in },
            pointerClicked: { _ in }
        )

        // Batch A: non-GUI tools execute concurrently and preserve original index order
        // even when an intermediate tool finishes much faster.
        let readRecorder = Recorder()
        let readCalls = [
            ChatCompletionsClient.ToolCall(callID: "r1", functionName: "list_running", argumentsJSON: "{}"),
            ChatCompletionsClient.ToolCall(callID: "r2", functionName: "list_browser_tabs", argumentsJSON: "{}"),
            ChatCompletionsClient.ToolCall(callID: "r3", functionName: "read_file", argumentsJSON: "{}")
        ]
        let readOutcomes = await agent.executeToolBatch(readCalls, callbacks: callbacks, stepNumber: 1) { toolCall, _ in
            readRecorder.activeCount += 1
            readRecorder.maxActiveCount = max(readRecorder.maxActiveCount, readRecorder.activeCount)
            defer { readRecorder.activeCount -= 1 }
            let delayNs: UInt64 = toolCall.callID == "r2" ? 20_000_000 : 180_000_000
            try? await Task.sleep(nanoseconds: delayNs)
            return TrollAgent.ToolOutcome(resultText: "done-\(toolCall.callID)")
        }
        #expect(readOutcomes.map(\.resultText) == ["done-r1", "done-r2", "done-r3"])
        #expect(readRecorder.maxActiveCount >= 2)

        // Batch B: GUI-locked tools are serialized strictly one at a time behind sharedGUIGate.
        let guiRecorder = Recorder()
        let guiCalls = [
            ChatCompletionsClient.ToolCall(callID: "g1", functionName: "click", argumentsJSON: "{}"),
            ChatCompletionsClient.ToolCall(callID: "g2", functionName: "move_window", argumentsJSON: "{}")
        ]
        let guiOutcomes = await agent.executeToolBatch(guiCalls, callbacks: callbacks, stepNumber: 2) { toolCall, _ in
            guiRecorder.activeCount += 1
            guiRecorder.maxActiveCount = max(guiRecorder.maxActiveCount, guiRecorder.activeCount)
            defer { guiRecorder.activeCount -= 1 }
            try? await Task.sleep(nanoseconds: 60_000_000)
            return TrollAgent.ToolOutcome(resultText: "gui-\(toolCall.callID)")
        }
        #expect(guiOutcomes.map(\.resultText) == ["gui-g1", "gui-g2"])
        #expect(guiRecorder.maxActiveCount == 1)
    }

    /// A chain of actions in one model turn (TrollToolChain): in order, the
    /// first failure stops the rest, and `finish` waits for a look at the result.
    @MainActor @Test func agentToolBatchRunsAnActionChainInOrderAndStopsAtTheFirstFailure() async {
        @MainActor
        final class Recorder {
            var ranCallIDs: [String] = []
        }
        let agent = TrollAgent(
            agentEndpoint: AgentEndpoint(baseURL: "http://127.0.0.1:11434/v1", modelName: "test", apiKey: nil, maximumSteps: 5)
        )
        let callbacks = TrollAgent.Callbacks(
            reportStatus: { _ in },
            askPermission: { _ in false },
            narrate: { _ in },
            pointerMoved: { _ in },
            pointerClicked: { _ in }
        )

        // The field was not found: nothing may be sent after it.
        let failingRecorder = Recorder()
        let failingChain = [
            ChatCompletionsClient.ToolCall(callID: "c1", functionName: "click_ui_element", argumentsJSON: "{}"),
            ChatCompletionsClient.ToolCall(callID: "c2", functionName: "set_text_field", argumentsJSON: "{}"),
            ChatCompletionsClient.ToolCall(callID: "c3", functionName: "press_keys", argumentsJSON: "{}")
        ]
        let failingOutcomes = await agent.executeToolBatch(failingChain, callbacks: callbacks, stepNumber: 1) { toolCall, _ in
            failingRecorder.ranCallIDs.append(toolCall.callID)
            return TrollAgent.ToolOutcome(resultText: toolCall.callID == "c2" ? "Error: nothing matched" : "done-\(toolCall.callID)")
        }
        #expect(failingRecorder.ranCallIDs == ["c1", "c2"])
        #expect(failingOutcomes.count == 3)
        #expect(failingOutcomes[2].resultText.hasPrefix("Skipped: set_text_field"))

        // A chain that works runs in order, but holds `finish` back.
        let workingRecorder = Recorder()
        let workingChain = [
            ChatCompletionsClient.ToolCall(callID: "w1", functionName: "set_text_field", argumentsJSON: "{}"),
            ChatCompletionsClient.ToolCall(callID: "w2", functionName: "press_keys", argumentsJSON: "{}"),
            ChatCompletionsClient.ToolCall(callID: "w3", functionName: "screenshot", argumentsJSON: "{}"),
            ChatCompletionsClient.ToolCall(callID: "w4", functionName: "finish", argumentsJSON: "{}")
        ]
        let workingOutcomes = await agent.executeToolBatch(workingChain, callbacks: callbacks, stepNumber: 2) { toolCall, _ in
            workingRecorder.ranCallIDs.append(toolCall.callID)
            return TrollAgent.ToolOutcome(resultText: "done-\(toolCall.callID)")
        }
        #expect(workingRecorder.ranCallIDs == ["w1", "w2", "w3"])
        #expect(workingOutcomes.map(\.resultText).prefix(3) == ["done-w1", "done-w2", "done-w3"])
        #expect(workingOutcomes[3].resultText == TrollToolChain.finishMustWaitResultText)
        #expect(workingOutcomes[3].finalReport == nil)
    }
}
