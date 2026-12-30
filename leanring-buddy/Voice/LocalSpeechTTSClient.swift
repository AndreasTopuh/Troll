//
//  LocalSpeechTTSClient.swift
//  leanring-buddy
//
//  Speaks responses without ElevenLabs. Engines are tried in this order:
//
//  0. Fish Audio (cloud, natural Indonesian/English voices) when
//     ~/Library/Application Support/Troll/.env is set up — see FishAudioTTSClient.
//  1. VoiceStudio (github.com/debpalash/VoiceStudio), a local
//     open-source voice-cloning app. It exposes an OpenAI-compatible
//     `POST /v1/audio/speech` endpoint on 127.0.0.1:3900, so Flow can speak in
//     a cloned voice.
//  2. Fallback: the voices built into macOS (AVSpeechSynthesizer), used when
//     VoiceStudio isn't running or fails — so Flow always has a voice.
//
//  Same interface as ElevenLabsTTSClient (speakText / isPlaying / stopPlayback)
//  so CompanionManager can swap between them.
//

import AVFoundation
import Foundation
import NaturalLanguage

@MainActor
final class LocalSpeechTTSClient {
    /// VoiceStudio's default backend address. If you moved it with
    /// OMNIVOICE_PORT, change the port here.
    private let voiceStudioSpeechEndpointURL = URL(string: "http://127.0.0.1:3900/v1/audio/speech")!

    /// Which VoiceStudio voice to use: a voice profile name or ID you created
    /// in VoiceStudio (for example your cloned voice), or "default".
    /// Change it without rebuilding:
    ///   defaults write <bundle id> flowVoiceStudioVoiceName "My Voice"
    private var voiceStudioVoiceName: String {
        UserDefaults.standard.string(forKey: "flowVoiceStudioVoiceName") ?? "default"
    }

    private let voiceStudioSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        // Local voice models need a few seconds per sentence; past this we
        // fall back to the macOS voice rather than leave the user waiting.
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 40
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// First-choice voice: Fish Audio (cloud), when its .env file is set up.
    /// nil means not configured, so Flow goes straight to the local engines.
    private let fishAudioTTSClient = FishAudioTTSClient()

    /// Plays Fish Audio / VoiceStudio audio. Kept alive so audio finishes playing.
    private var voiceStudioAudioPlayer: AVAudioPlayer?

    /// Kept alive for the whole app session; creating a synthesizer per
    /// utterance would cut audio off when the old one is deallocated.
    private let fallbackSpeechSynthesizer = AVSpeechSynthesizer()

    private var beatSequenceTask: Task<Void, Never>?
    private var beatSynthesisTasks: [Int: Task<Data, Error>] = [:]
    private var activeSequenceGeneration: UInt64 = 0
    private var isPlayingBeatSequence = false
    private var currentSpokenCleanText = ""

    /// Clean spoken text currently being played (used to suppress speaker echo during voice barge-in).
    var activeSpokenCleanText: String {
        isPlaying ? currentSpokenCleanText : ""
    }

    var onPlaybackStateChanged: (() -> Void)?

    /// Starts speaking `text` in conversational beats and returns once Beat 1 playback has begun.
    func speakText(_ text: String) async throws {
        try Task.checkCancellation()
        stopPlayback()

        activeSequenceGeneration &+= 1
        let sequenceGeneration = activeSequenceGeneration
        let cleanFullText = TrollSpeechBeats.stripVoiceTags(text)
        let beats = TrollSpeechBeats.prepareBeats(for: text)
        guard !beats.isEmpty else { return }
        currentSpokenCleanText = cleanFullText

        if let fishClient = fishAudioTTSClient {
            do {
                let initialPrefetchCount = min(TrollSpeechBeats.lookaheadCount, beats.count)
                for beatIndex in 0..<initialPrefetchCount {
                    beatSynthesisTasks[beatIndex] = makeFishSynthesisTask(
                        for: beats[beatIndex],
                        using: fishClient
                    )
                }

                guard let firstTask = beatSynthesisTasks[0] else { return }
                let firstAudioData = try await withTaskCancellationHandler {
                    try await firstTask.value
                } onCancel: {
                    firstTask.cancel()
                }
                beatSynthesisTasks[0] = nil
                try Task.checkCancellation()
                guard sequenceGeneration == activeSequenceGeneration else {
                    throw CancellationError()
                }

                let firstPlayer = try AVAudioPlayer(data: firstAudioData)
                firstPlayer.prepareToPlay()
                voiceStudioAudioPlayer = firstPlayer
                isPlayingBeatSequence = beats.count > 1
                firstPlayer.play()
                onPlaybackStateChanged?()
                print("🔊 Fish Audio TTS beat 1/\(beats.count): playing \(firstAudioData.count / 1024)KB — \(beats[0].taggedText.prefix(48))")

                if beats.count > 1 {
                    beatSequenceTask = Task { @MainActor [weak self] in
                        await self?.playRemainingFishBeats(
                            beats,
                            startingAfterIndex: 0,
                            fishClient: fishClient,
                            generation: sequenceGeneration
                        )
                    }
                }
                return
            } catch {
                cancelAllBeatTasks()
                isPlayingBeatSequence = false
                currentSpokenCleanText = ""
                onPlaybackStateChanged?()
                // Stopping Troll cancels the request; that is not a Fish
                // failure, so don't fall back to another (robotic) voice.
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                print("⚠️ Fish Audio unavailable (\(error.localizedDescription)) — trying VoiceStudio")
            }
        }

        do {
            let generatedAudioData = try await requestVoiceStudioSpeech(for: cleanFullText)
            try Task.checkCancellation()
            guard sequenceGeneration == activeSequenceGeneration else {
                throw CancellationError()
            }
            let audioPlayer = try AVAudioPlayer(data: generatedAudioData)
            voiceStudioAudioPlayer = audioPlayer
            audioPlayer.play()
            onPlaybackStateChanged?()
            print("🔊 VoiceStudio TTS: playing \(generatedAudioData.count / 1024)KB with voice \"\(voiceStudioVoiceName)\"")
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            print("⚠️ VoiceStudio unavailable (\(error.localizedDescription)) — using macOS voice")
            speakWithBuiltInMacVoice(cleanFullText)
            onPlaybackStateChanged?()
        }
    }

    /// Whether speech is currently playing (either engine, including inter-beat lookahead gaps).
    var isPlaying: Bool {
        isPlayingBeatSequence
            || (voiceStudioAudioPlayer?.isPlaying ?? false)
            || fallbackSpeechSynthesizer.isSpeaking
    }

    /// Stops any in-progress speech and pending beat synthesis immediately.
    func stopPlayback() {
        activeSequenceGeneration &+= 1
        beatSequenceTask?.cancel()
        beatSequenceTask = nil
        cancelAllBeatTasks()
        isPlayingBeatSequence = false
        currentSpokenCleanText = ""
        voiceStudioAudioPlayer?.stop()
        voiceStudioAudioPlayer = nil
        if fallbackSpeechSynthesizer.isSpeaking {
            fallbackSpeechSynthesizer.stopSpeaking(at: .immediate)
        }
        onPlaybackStateChanged?()
    }

    private func makeFishSynthesisTask(
        for beat: TrollSpeechBeats.SpeechBeat,
        using fishClient: FishAudioTTSClient
    ) -> Task<Data, Error> {
        let taggedText = beat.taggedText
        let languageCode = Self.detectLanguageCode(of: beat.cleanText)
        return Task {
            try await fishClient.synthesizeSpeech(for: taggedText, languageCode: languageCode)
        }
    }

    private func cancelAllBeatTasks() {
        for task in beatSynthesisTasks.values {
            task.cancel()
        }
        beatSynthesisTasks.removeAll()
    }

    @MainActor
    private func playRemainingFishBeats(
        _ beats: [TrollSpeechBeats.SpeechBeat],
        startingAfterIndex currentIndex: Int,
        fishClient: FishAudioTTSClient,
        generation: UInt64
    ) async {
        defer {
            if activeSequenceGeneration == generation {
                isPlayingBeatSequence = false
                currentSpokenCleanText = ""
                cancelAllBeatTasks()
                onPlaybackStateChanged?()
            }
        }

        for beatIndex in currentIndex..<(beats.count - 1) {
            // Wait for the currently playing beat to finish.
            while !Task.isCancelled && activeSequenceGeneration == generation
                    && ((voiceStudioAudioPlayer?.isPlaying ?? false) || fallbackSpeechSynthesizer.isSpeaking) {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard !Task.isCancelled && activeSequenceGeneration == generation else { return }

            let nextIndex = beatIndex + 1
            let prefetchIndex = beatIndex + TrollSpeechBeats.lookaheadCount
            if prefetchIndex < beats.count && beatSynthesisTasks[prefetchIndex] == nil {
                beatSynthesisTasks[prefetchIndex] = makeFishSynthesisTask(
                    for: beats[prefetchIndex],
                    using: fishClient
                )
            }

            let gapDeadline = DispatchTime.now().uptimeNanoseconds + TrollSpeechBeats.beatGapNanoseconds
            let nextTask = beatSynthesisTasks[nextIndex] ?? makeFishSynthesisTask(
                for: beats[nextIndex],
                using: fishClient
            )
            beatSynthesisTasks[nextIndex] = nextTask

            do {
                let nextAudioData = try await nextTask.value
                beatSynthesisTasks[nextIndex] = nil
                guard !Task.isCancelled && activeSequenceGeneration == generation else { return }

                let now = DispatchTime.now().uptimeNanoseconds
                if now < gapDeadline {
                    try? await Task.sleep(nanoseconds: gapDeadline - now)
                }
                guard !Task.isCancelled && activeSequenceGeneration == generation else { return }

                let nextPlayer = try AVAudioPlayer(data: nextAudioData)
                nextPlayer.prepareToPlay()
                voiceStudioAudioPlayer = nextPlayer
                nextPlayer.play()
                print("🔊 Fish Audio TTS beat \(nextIndex + 1)/\(beats.count): playing \(nextAudioData.count / 1024)KB — \(beats[nextIndex].taggedText.prefix(48))")
            } catch {
                beatSynthesisTasks[nextIndex] = nil
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    return
                }
                print("⚠️ Fish Audio beat \(nextIndex + 1) failed (\(error.localizedDescription)) — speaking beat locally")
                await speakSingleFallbackBeat(beats[nextIndex].cleanText, generation: generation)
            }
        }

        // Wait for the final beat to finish before clearing `isPlayingBeatSequence`.
        while !Task.isCancelled && activeSequenceGeneration == generation
                && ((voiceStudioAudioPlayer?.isPlaying ?? false) || fallbackSpeechSynthesizer.isSpeaking) {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    @MainActor
    private func speakSingleFallbackBeat(_ cleanText: String, generation: UInt64) async {
        guard !Task.isCancelled && activeSequenceGeneration == generation else { return }
        do {
            let fallbackAudio = try await requestVoiceStudioSpeech(for: cleanText)
            guard !Task.isCancelled && activeSequenceGeneration == generation else { return }
            let player = try AVAudioPlayer(data: fallbackAudio)
            player.prepareToPlay()
            voiceStudioAudioPlayer = player
            player.play()
        } catch {
            guard !Task.isCancelled && activeSequenceGeneration == generation else { return }
            speakWithBuiltInMacVoice(cleanText)
        }
    }

    // MARK: - VoiceStudio

    private func requestVoiceStudioSpeech(for text: String) async throws -> Data {
        var requestBody: [String: Any] = [
            "model": "omnivoice",
            "input": text,
            "voice": voiceStudioVoiceName,
            "response_format": "mp3"
        ]
        // Tell the engine the language so Indonesian is pronounced as Indonesian.
        if let detectedLanguageCode = Self.detectLanguageCode(of: text) {
            requestBody["language"] = detectedLanguageCode
        }

        var request = URLRequest(url: voiceStudioSpeechEndpointURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        let (responseData, response) = try await voiceStudioSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            let errorBody = String(data: responseData.prefix(300), encoding: .utf8) ?? ""
            throw NSError(domain: "VoiceStudioTTS", code: statusCode,
                          userInfo: [NSLocalizedDescriptionKey: "VoiceStudio error (\(statusCode)): \(errorBody)"])
        }
        return responseData
    }

    // MARK: - Built-in macOS Voice Fallback

    private func speakWithBuiltInMacVoice(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.voiceMatchingLanguage(of: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        fallbackSpeechSynthesizer.speak(utterance)
        print("🔊 macOS TTS: speaking \(text.count) chars in \(utterance.voice?.language ?? "default voice")")
    }

    /// ISO 639-1 code of the text's main language (for example "id" or "en").
    nonisolated static func detectLanguageCode(of text: String) -> String? {
        let languageRecognizer = NLLanguageRecognizer()
        // Short replies ("test", "Sudah.") are ambiguous; Flow's users speak
        // Indonesian or English, so tilt detection toward those two.
        languageRecognizer.languageHints = [.indonesian: 0.45, .english: 0.45]
        languageRecognizer.processString(text)
        return languageRecognizer.dominantLanguage?.rawValue
    }

    /// The model replies in whatever language the user spoke, so pick an
    /// installed macOS voice for that language (for example an Indonesian
    /// voice for an Indonesian reply). Falls back to the system default voice.
    nonisolated static func voiceMatchingLanguage(of text: String) -> AVSpeechSynthesisVoice? {
        guard let detectedLanguageCode = detectLanguageCode(of: text) else {
            return nil
        }

        let installedVoicesForLanguage = AVSpeechSynthesisVoice.speechVoices().filter { installedVoice in
            installedVoice.language.hasPrefix(detectedLanguageCode)
        }
        // Prefer the nicer-sounding enhanced/premium voices if the user has
        // downloaded any (System Settings → Accessibility → Spoken Content).
        let highestQualityVoice = installedVoicesForLanguage.max { firstVoice, secondVoice in
            firstVoice.quality.rawValue < secondVoice.quality.rawValue
        }
        return highestQualityVoice
    }
}
