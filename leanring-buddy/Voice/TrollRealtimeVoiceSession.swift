//
//  TrollRealtimeVoiceSession.swift
//  leanring-buddy
//
//  Realtime voice for Troll using the Gemini Live API (model gemini-3.8-live)
//  over a WebSocket. Gemini listens and talks back instantly; when the user
//  wants something done on the Mac, Gemini calls our `do_task` tool and
//  Troll's computer agent (Claude Sonnet) does the work.
//
//  Protocol verified with a real session on 2026-11-12:
//    wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=KEY
//    → {"setup": …}  ← {"setupComplete": {}}  (~1.2s)
//    → {"realtimeInput": {"audio": {"data": base64 PCM16 16kHz mono, "mimeType": "audio/pcm;rate=16000"}}}
//    ← {"serverContent": {"modelTurn": {"parts": [{"inlineData": {"mimeType": "audio/pcm;rate=24000", "data": …}}]}}}
//    ← {"toolCall": {"functionCalls": [{"id", "name", "args"}]}}
//    → {"toolResponse": {"functionResponses": [{"id", "name", "response": {"result", "scheduling"}}]}}
//
//  Audio: a listen-only engine for the mic and a separate play-only engine
//  for Troll's voice. The mic is muted while Troll speaks (no echo).
//

import AVFoundation
import CoreAudio
import Foundation

@MainActor
final class TrollRealtimeVoiceSession {
    struct ToolCall {
        let callID: String
        let functionName: String
        let arguments: [String: Any]
    }

    struct Callbacks {
        let onReady: () -> Void
        let onToolCall: (ToolCall) -> Void
        let onUserSpeech: (String) -> Void
        let onTrollSpeech: (String) -> Void
        let onMicrophoneLevel: (CGFloat) -> Void
        let onEnded: (String) -> Void
    }

    /// Speech-to-speech model candidates, tried in order. Google Search is omitted
    /// so Gemini Live focuses on voice while Claude (`do_task`) handles tools and web
    /// lookups, which also allows `gemini-3.8-live` to connect on Free Tier keys.
    nonisolated static let modelCandidates = ["models/gemini-3.8-live", "models/gemini-2.5-flash-native-audio-latest"]
    nonisolated static let defaultCustomVocabulary = [
        "Troll", "Antigravity", "AG3NT", "Qwen", "Ollama", "OpenRouter",
        "Bedrock", "WhatsApp", "Xcode", "backend", "cancel", "discontinue"
    ]
    private static let webSocketBaseURL = "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    private let apiKeys: [String]
    private let systemInstructionText: String
    private let toolDeclarations: [[String: Any]]
    private let callbacks: Callbacks

    private var webSocketTask: URLSessionWebSocketTask?
    /// Remembered only for the current app launch so a fresh launch always retries
    /// `gemini-3.8-live` first, while mid-session fallback skips repeated rejections.
    private static var preferredModelForCurrentLaunch: String?
    private lazy var connectionAttempts: [(modelName: String, apiKeyIndex: Int)] = Self.orderedConnectionAttempts(
        keyCount: apiKeys.count,
        preferredModelName: Self.preferredModelForCurrentLaunch
    )
    private var currentConnectionAttemptIndex = 0

    /// Returns `(modelName, apiKeyIndex)` attempts with `preferredModelName` first when valid.
    nonisolated static func orderedConnectionAttempts(
        modelCandidates: [String] = modelCandidates,
        keyCount: Int,
        preferredModelName: String?
    ) -> [(modelName: String, apiKeyIndex: Int)] {
        guard keyCount > 0 else { return [] }
        let orderedModelNames: [String]
        if let preferredModelName, modelCandidates.contains(preferredModelName) {
            orderedModelNames = [preferredModelName] + modelCandidates.filter { $0 != preferredModelName }
        } else {
            orderedModelNames = modelCandidates
        }
        return orderedModelNames.flatMap { candidateModelName in
            (0..<keyCount).map { apiKeyIndex in (candidateModelName, apiKeyIndex) }
        }
    }
    /// Lets a dropped connection resume the same conversation (Gemini keeps the context).
    private var latestSessionResumptionHandle: String?
    private var reconnectionsAfterDrop = 0
    private static let maximumReconnectionsAfterDrop = 3
    private var hasAnnouncedReady = false
    private var hasReceivedSetupComplete = false
    private var isClosed = false

    /// Two separate engines: one only listens, one only plays. Apple's
    /// combined voice-processing engine failed on this Mac (error -10875,
    /// "client-side input and output formats do not match", with virtual audio
    /// devices present), while a listen-only engine — like the wake-word
    /// listener's — works reliably.
    private var microphoneEngine = AVAudioEngine()
    private var speakerEngine = AVAudioEngine()
    private var speechPlayerNode = AVAudioPlayerNode()
    /// Gemini speaks 16-bit PCM at 24 kHz mono; the player takes Float32.
    private let speechPlaybackFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    /// Gemini listens to 16-bit PCM at 16 kHz mono.
    private let microphoneSendFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    private var microphoneConverter: AVAudioConverter?
    private var scheduledSpeechBufferCount = 0
    /// For the spend estimate: when listening started and how much Troll said.
    private var sessionReadyDate: Date?
    private var spokenAudioSeconds = 0.0

    /// True while Troll's voice is coming out of the speakers.
    var isTrollSpeaking: Bool { scheduledSpeechBufferCount > 0 }

    init(apiKeys: [String], systemInstructionText: String, toolDeclarations: [[String: Any]], callbacks: Callbacks) {
        self.apiKeys = apiKeys
        self.systemInstructionText = systemInstructionText
        self.toolDeclarations = toolDeclarations
        self.callbacks = callbacks
    }

    // MARK: - Lifecycle

    func start() {
        guard !apiKeys.isEmpty else {
            callbacks.onEnded("No Gemini API key in the .env file.")
            return
        }
        Task {
            // Give the wake-word listener a moment to fully release the mic.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !isClosed else { return }
            do {
                try await startAudioEngines()
            } catch {
                stop()
                callbacks.onEnded("Microphone/speaker could not start: \(error.localizedDescription)")
                return
            }
            connectWebSocket()
        }
    }

    func stop() {
        guard !isClosed else { return }
        isClosed = true
        if let sessionReadyDate {
            // Gemini bills audio per minute: everything streamed in, plus what Troll said.
            let listeningMinutes = Date().timeIntervalSince(sessionReadyDate) / 60
            let estimatedCost = listeningMinutes * TrollSpendTracker.geminiAudioInputDollarsPerMinute
                + (spokenAudioSeconds / 60) * TrollSpendTracker.geminiAudioOutputDollarsPerMinute
            TrollSpendTracker.addSpend(estimatedCost)
            print(String(format: "💰 Realtime session ≈ $%.4f (%.1f min listening, %.0fs speaking)", estimatedCost, listeningMinutes, spokenAudioSeconds))
        }
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        tearDownAudioEngines()
        scheduledSpeechBufferCount = 0
        print("⚡ Realtime session closed")
    }

    // MARK: - Sending

    /// Typed context for the model (for example "greet the user" or a
    /// permission question from the computer agent).
    func sendText(_ text: String) {
        sendJSON(["realtimeInput": ["text": text]])
    }

    func sendToolResult(for toolCall: ToolCall, result: String, scheduling: String = "INTERRUPT") {
        sendJSON(["toolResponse": ["functionResponses": [[
            "id": toolCall.callID,
            "name": toolCall.functionName,
            "response": ["result": result, "scheduling": scheduling]
        ]]]])
    }

    private nonisolated func sendJSONFromAnyThread(_ jsonObject: [String: Any], over socket: URLSessionWebSocketTask?) {
        guard let socket,
              let jsonData = try? JSONSerialization.data(withJSONObject: jsonObject),
              let jsonText = String(data: jsonData, encoding: .utf8) else { return }
        socket.send(.string(jsonText)) { sendError in
            if let sendError { print("⚠️ Realtime send failed: \(sendError.localizedDescription)") }
        }
    }

    private func sendJSON(_ jsonObject: [String: Any]) {
        sendJSONFromAnyThread(jsonObject, over: webSocketTask)
    }

    // MARK: - WebSocket

    /// Builds the `BidiGenerateContentSetup` payload for Gemini Live without built-in
    /// `googleSearch` (which triggers Free Tier quota rejection on `gemini-3.8-live`);
    /// web lookups and computer tool calling are delegated to Claude via `do_task`.
    nonisolated static func buildSetupPayload(
        modelName: String,
        systemInstructionText: String,
        toolDeclarations: [[String: Any]],
        sessionResumptionHandle: String?
    ) -> [String: Any] {
        var setup: [String: Any] = [
            "model": modelName,
            "generationConfig": [
                "responseModalities": ["AUDIO"],
                "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": "Charon"]]]
            ],
            "systemInstruction": ["parts": [["text": systemInstructionText]]],
            // Language hints: prioritize English first while keeping Indonesian recognition active,
            // and bias domain terms + SMART disfluency cleanup.
            "inputAudioTranscription": [
                "languageCodes": ["en-US", "id-ID"],
                "customVocabulary": defaultCustomVocabulary,
                "mode": "SMART"
            ],
            "outputAudioTranscription": [String: Any](),
            "realtimeInputConfig": [
                "automaticActivityDetection": ["silenceDurationMs": 700]
            ],
            // Free tier allows 65K tokens per minute; the whole conversation is
            // re-read every turn, so long sessions are compacted to stay small.
            "contextWindowCompression": ["triggerTokens": 24_000, "slidingWindow": ["targetTokens": 12_000]],
            // Resumption handles let a dropped connection continue the same conversation.
            "sessionResumption": sessionResumptionHandle.map { ["handle": $0] } ?? [String: Any]()
        ]
        if !toolDeclarations.isEmpty {
            setup["tools"] = [["functionDeclarations": toolDeclarations]]
        }
        return ["setup": setup]
    }

    private func connectWebSocket() {
        guard !isClosed else { return }
        hasReceivedSetupComplete = false
        let currentConnectionAttempt = connectionAttempts[currentConnectionAttemptIndex]
        let apiKey = apiKeys[currentConnectionAttempt.apiKeyIndex]
        guard let webSocketURL = URL(string: "\(Self.webSocketBaseURL)?key=\(apiKey)") else { return }
        let newWebSocketTask = URLSession.shared.webSocketTask(with: webSocketURL)
        webSocketTask = newWebSocketTask
        newWebSocketTask.resume()
        print("⚡ Realtime: connecting \(currentConnectionAttempt.modelName) (key slot \(currentConnectionAttempt.apiKeyIndex + 1) of \(apiKeys.count))\(latestSessionResumptionHandle == nil ? "" : ", resuming the conversation")")

        sendJSON(
            Self.buildSetupPayload(
                modelName: currentConnectionAttempt.modelName,
                systemInstructionText: systemInstructionText,
                toolDeclarations: toolDeclarations,
                sessionResumptionHandle: latestSessionResumptionHandle
            )
        )
        receiveNextMessage(on: newWebSocketTask)
    }

    private func receiveNextMessage(on socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] receiveResult in
            Task { @MainActor in
                guard let self, !self.isClosed, socket === self.webSocketTask else { return }
                switch receiveResult {
                case .failure(let receiveError):
                    self.handleConnectionFailure(receiveError, socket: socket)
                case .success(let socketMessage):
                    var messageData: Data?
                    switch socketMessage {
                    case .string(let messageText): messageData = messageText.data(using: .utf8)
                    case .data(let binaryData): messageData = binaryData
                    @unknown default: break
                    }
                    if let messageData,
                       let serverMessage = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any] {
                        self.handleServerMessage(serverMessage)
                    }
                    self.receiveNextMessage(on: socket)
                }
            }
        }
    }

    private func handleConnectionFailure(_ connectionError: Error, socket: URLSessionWebSocketTask) {
        let closeReason = socket.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        print("⚠️ Realtime connection ended: \(connectionError.localizedDescription) \(closeReason)")
        // Rejected before setup (quota, invalid key, model unavailable): try the next model/key pair.
        if !hasReceivedSetupComplete && currentConnectionAttemptIndex + 1 < connectionAttempts.count {
            currentConnectionAttemptIndex += 1
            latestSessionResumptionHandle = nil // a handle only works on the model that created it
            connectWebSocket()
            return
        }
        // Dropped in the middle of a conversation (time limit, network): reconnect and resume.
        if hasReceivedSetupComplete && reconnectionsAfterDrop < Self.maximumReconnectionsAfterDrop {
            reconnectionsAfterDrop += 1
            print("⚡ Realtime: connection dropped — reconnecting (\(reconnectionsAfterDrop)/\(Self.maximumReconnectionsAfterDrop))")
            speechPlayerNode.stop()
            scheduledSpeechBufferCount = 0
            speechPlayerNode.play()
            connectWebSocket()
            return
        }
        let endReason = closeReason.isEmpty ? connectionError.localizedDescription : closeReason
        stop()
        callbacks.onEnded(endReason)
    }

    private func handleServerMessage(_ serverMessage: [String: Any]) {
        if serverMessage["setupComplete"] != nil {
            hasReceivedSetupComplete = true
            if sessionReadyDate == nil { sessionReadyDate = Date() }
            let connectedModelName = connectionAttempts[currentConnectionAttemptIndex].modelName
            print("⚡ Realtime: ready on \(connectedModelName)")
            Self.preferredModelForCurrentLaunch = connectedModelName
            // Greet only once; a reconnection continues the conversation silently.
            if !hasAnnouncedReady {
                hasAnnouncedReady = true
                callbacks.onReady()
            }
        }

        if let serverContent = serverMessage["serverContent"] as? [String: Any] {
            if serverContent["interrupted"] as? Bool == true {
                // The user started talking over Troll: stop speaking right away.
                speechPlayerNode.stop()
                scheduledSpeechBufferCount = 0
                speechPlayerNode.play()
            }
            if let modelTurnParts = (serverContent["modelTurn"] as? [String: Any])?["parts"] as? [[String: Any]] {
                for modelTurnPart in modelTurnParts {
                    if let inlineData = modelTurnPart["inlineData"] as? [String: Any],
                       let base64Audio = inlineData["data"] as? String,
                       let pcmAudioData = Data(base64Encoded: base64Audio) {
                        playSpeechAudio(pcm16Data: pcmAudioData)
                    }
                }
            }
            if let userSpeechText = (serverContent["inputTranscription"] as? [String: Any])?["text"] as? String {
                callbacks.onUserSpeech(userSpeechText)
            }
            if let trollSpeechText = (serverContent["outputTranscription"] as? [String: Any])?["text"] as? String {
                callbacks.onTrollSpeech(trollSpeechText)
            }
        }

        if let toolCallMessage = serverMessage["toolCall"] as? [String: Any],
           let functionCalls = toolCallMessage["functionCalls"] as? [[String: Any]] {
            for functionCall in functionCalls {
                guard let callID = functionCall["id"] as? String,
                      let functionName = functionCall["name"] as? String else { continue }
                callbacks.onToolCall(ToolCall(
                    callID: callID,
                    functionName: functionName,
                    arguments: functionCall["args"] as? [String: Any] ?? [:]
                ))
            }
        }

        if let resumptionUpdate = serverMessage["sessionResumptionUpdate"] as? [String: Any],
           resumptionUpdate["resumable"] as? Bool == true,
           let newResumptionHandle = resumptionUpdate["newHandle"] as? String, !newResumptionHandle.isEmpty {
            latestSessionResumptionHandle = newResumptionHandle
        }

        if let goAwayMessage = serverMessage["goAway"] as? [String: Any] {
            print("⚡ Realtime: server will close soon (\(goAwayMessage["timeLeft"] ?? "?"))")
        }
    }

    // MARK: - Audio

    /// Starts the speaker and microphone engines. If the audio system is still
    /// reconfiguring (for example right after the wake-word listener released
    /// the mic), waits briefly and tries once more.
    private func startAudioEngines() async throws {
        do {
            try configureAndStartAudioEngines()
        } catch {
            print("⚠️ Realtime audio: first start failed (\(error.localizedDescription)) — retrying in 0.6s")
            tearDownAudioEngines()
            try await Task.sleep(nanoseconds: 600_000_000)
            try configureAndStartAudioEngines()
        }
        print("⚡ Realtime audio: started — \(Self.defaultOutputDeviceIsHeadphones() ? "headphones: you can talk over Troll" : "speakers: mic muted while Troll speaks")")
    }

    private func tearDownAudioEngines() {
        microphoneEngine.inputNode.removeTap(onBus: 0)
        microphoneEngine.stop()
        speechPlayerNode.stop()
        speakerEngine.stop()
        // Fresh engines: a failed engine keeps broken internal state.
        microphoneEngine = AVAudioEngine()
        speakerEngine = AVAudioEngine()
        speechPlayerNode = AVAudioPlayerNode()
    }

    private func configureAndStartAudioEngines() throws {
        // Speaker: player → mixer → default output (the mixer converts 24 kHz).
        speakerEngine.attach(speechPlayerNode)
        speakerEngine.connect(speechPlayerNode, to: speakerEngine.mainMixerNode, format: speechPlaybackFormat)
        speakerEngine.prepare()
        try speakerEngine.start()
        speechPlayerNode.play()

        // Microphone: tap the input in its native format, convert to 16 kHz PCM16.
        let microphoneInputNode = microphoneEngine.inputNode
        let microphoneFormat = microphoneInputNode.outputFormat(forBus: 0)
        guard microphoneFormat.sampleRate > 0, microphoneFormat.channelCount > 0 else {
            throw NSError(domain: "TrollRealtimeVoiceSession", code: 1, userInfo: [NSLocalizedDescriptionKey: "No usable microphone format."])
        }
        microphoneConverter = AVAudioConverter(from: microphoneFormat, to: microphoneSendFormat)
        let sendFormat = microphoneSendFormat
        let converter = microphoneConverter

        microphoneInputNode.installTap(onBus: 0, bufferSize: 2048, format: microphoneFormat) { [weak self] microphoneBuffer, _ in
            // Troll Care's sound types (does nothing unless switched on; nothing is recorded).
            TrollSoundListener.shared.analyze(microphoneBuffer)
            guard let self, let converter else { return }
            // Runs on the audio thread: convert to 16 kHz PCM16 and send.
            let outputFrameCapacity = AVAudioFrameCount(Double(microphoneBuffer.frameLength) * sendFormat.sampleRate / microphoneFormat.sampleRate) + 32
            guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: sendFormat, frameCapacity: outputFrameCapacity) else { return }
            var hasProvidedInput = false
            var conversionError: NSError?
            converter.convert(to: convertedBuffer, error: &conversionError) { _, inputStatus in
                if hasProvidedInput {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                hasProvidedInput = true
                inputStatus.pointee = .haveData
                return microphoneBuffer
            }
            guard conversionError == nil, convertedBuffer.frameLength > 0,
                  let int16Samples = convertedBuffer.int16ChannelData?[0] else { return }

            let sampleCount = Int(convertedBuffer.frameLength)
            let pcmData = Data(bytes: int16Samples, count: sampleCount * MemoryLayout<Int16>.size)
            var squaredSum: Float = 0
            for sampleIndex in 0..<sampleCount {
                let normalizedSample = Float(int16Samples[sampleIndex]) / Float(Int16.max)
                squaredSum += normalizedSample * normalizedSample
            }
            let microphoneLevel = CGFloat(min(sqrt(squaredSum / Float(max(sampleCount, 1))) * 10, 1))

            Task { @MainActor in
                guard !self.isClosed, self.hasReceivedSetupComplete else { return }
                // Through speakers the mic would hear Troll's own voice, so it is
                // muted while Troll talks. With headphones there is no echo, so the
                // user can talk over Troll (Gemini then stops and listens).
                guard !self.isTrollSpeaking || self.isOutputGoingToHeadphones() else { return }
                self.sendJSON(["realtimeInput": ["audio": [
                    "data": pcmData.base64EncodedString(),
                    "mimeType": "audio/pcm;rate=16000"
                ]]])
                self.callbacks.onMicrophoneLevel(microphoneLevel)
            }
        }
        microphoneEngine.prepare()
        try microphoneEngine.start()
    }

    private var cachedHeadphonesCheckResult = false
    private var cachedHeadphonesCheckDate = Date.distantPast

    /// Headphones = Bluetooth/AirPods output, or the built-in jack's
    /// "headphones" data source. Re-checked at most every 2 seconds.
    private func isOutputGoingToHeadphones() -> Bool {
        if Date().timeIntervalSince(cachedHeadphonesCheckDate) < 2 { return cachedHeadphonesCheckResult }
        cachedHeadphonesCheckDate = Date()
        cachedHeadphonesCheckResult = Self.defaultOutputDeviceIsHeadphones()
        return cachedHeadphonesCheckResult
    }

    nonisolated static func defaultOutputDeviceIsHeadphones() -> Bool {
        var defaultOutputDeviceID = AudioDeviceID(0)
        var propertySize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultOutputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultOutputAddress, 0, nil, &propertySize, &defaultOutputDeviceID) == noErr else {
            return false
        }

        var transportType = UInt32(0)
        propertySize = UInt32(MemoryLayout<UInt32>.size)
        var transportTypeAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(defaultOutputDeviceID, &transportTypeAddress, 0, nil, &propertySize, &transportType) == noErr,
           transportType == kAudioDeviceTransportTypeBluetooth || transportType == kAudioDeviceTransportTypeBluetoothLE {
            return true
        }

        var outputDataSource = UInt32(0)
        propertySize = UInt32(MemoryLayout<UInt32>.size)
        var dataSourceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let headphonesDataSourceCode: UInt32 = 0x6864_706E // 'hdpn'
        if AudioObjectGetPropertyData(defaultOutputDeviceID, &dataSourceAddress, 0, nil, &propertySize, &outputDataSource) == noErr,
           outputDataSource == headphonesDataSourceCode {
            return true
        }
        return false
    }

    private func playSpeechAudio(pcm16Data: Data) {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0,
              let speechBuffer = AVAudioPCMBuffer(pcmFormat: speechPlaybackFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let floatSamples = speechBuffer.floatChannelData?[0] else { return }
        speechBuffer.frameLength = AVAudioFrameCount(sampleCount)
        spokenAudioSeconds += Double(sampleCount) / 24_000
        pcm16Data.withUnsafeBytes { rawBuffer in
            let int16Samples = rawBuffer.bindMemory(to: Int16.self)
            for sampleIndex in 0..<sampleCount {
                floatSamples[sampleIndex] = Float(Int16(littleEndian: int16Samples[sampleIndex])) / Float(Int16.max)
            }
        }
        scheduledSpeechBufferCount += 1
        speechPlayerNode.scheduleBuffer(speechBuffer) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.scheduledSpeechBufferCount = max(0, self.scheduledSpeechBufferCount - 1)
            }
        }
        if !speechPlayerNode.isPlaying {
            speechPlayerNode.play()
        }
    }
}
