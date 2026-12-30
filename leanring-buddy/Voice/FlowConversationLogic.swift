//
//  FlowConversationLogic.swift
//  leanring-buddy
//
//  Pure decision logic for the "Hi Troll" conversation mode, kept free of
//  audio/AppKit so it can be unit tested:
//    - WakePhraseMatcher: does a live transcript contain "hi flow"?
//    - ConversationEndPhraseMatcher: did the user say "that's all" / "sudah"?
//    - EndOfUtteranceDetector: has the user finished speaking (silence)?
//

import Foundation

enum WakePhraseMatcher {
    nonisolated enum BargeInDecision: Equatable, Sendable {
        case none
        case stopOnly
        case interruptAndListen
    }

    /// Speech recognition hears "hi troll" / "wake up troll" in many ways ("hey trol",
    /// "high troll", "hi trawl", "weak up troll"), so accept those wake phrases.
    nonisolated static func containsWakePhrase(_ transcript: String) -> Bool {
        let trollNames = #"(troll|trol|trolls|troll's|trawl|trolley|troy|drol|droll)"#
        let prefixWakePattern = #"\b(hi|hey|hay|hai|high|hello|halo|hallo|oi|okay|ok|wake[\s-]+up|wakeup|weak[\s-]+up|wake)[\s,.!]+"# + trollNames + #"\b"#
        let suffixWakePattern = #"\b"# + trollNames + #"[\s,.!]+(wake[\s-]+up|wakeup|weak[\s-]+up)\b"#
        return transcript.range(of: prefixWakePattern, options: [.regularExpression, .caseInsensitive]) != nil
            || transcript.range(of: suffixWakePattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private nonisolated static let pureStopWords: Set<String> = [
        "stop", "berhenti", "diam", "cukup", "cancel", "batal"
    ]

    private nonisolated static let redirectInterruptWords: Set<String> = [
        "troll", "trol", "trolls", "trawl", "trolley", "troy", "drol", "droll",
        "tunggu", "sebentar", "wait", "permisi", "excuse"
    ]

    /// Classifies speech heard while Troll is speaking/working so the user can
    /// interrupt by voice without speaker echo self-triggering.
    nonisolated static func classifyBargeIn(
        heardTranscript: String,
        ignoringSpokenText trollSpokenText: String,
        isOnHeadphones: Bool
    ) -> BargeInDecision {
        let heardWords = normalizedWords(heardTranscript)
        guard !heardWords.isEmpty else { return .none }

        let tailWords = Array(heardWords.suffix(4))
        let tailText = tailWords.joined(separator: " ")
        let lastTwoWords = Array(tailWords.suffix(2))

        if isOnHeadphones {
            if lastTwoWords.contains(where: { pureStopWords.contains($0) }) {
                return .stopOnly
            }
            if containsWakePhrase(tailText)
                || tailWords.contains(where: { redirectInterruptWords.contains($0) })
                || heardWords.count >= 2 {
                return .interruptAndListen
            }
            return .none
        }

        let spokenWords = normalizedWords(trollSpokenText)
        func wasSpokenByTroll(_ word: String) -> Bool {
            spokenWords.contains { $0 == word || $0.hasPrefix(word) }
        }

        if containsWakePhrase(tailText), !wasSpokenByTroll("troll") {
            return .interruptAndListen
        }

        let freshTailWords = tailWords.filter { !wasSpokenByTroll($0) }
        if freshTailWords.contains(where: { redirectInterruptWords.contains($0) }) {
            return .interruptAndListen
        }
        if lastTwoWords.contains(where: { pureStopWords.contains($0) && !wasSpokenByTroll($0) }) {
            return .stopOnly
        }
        return .none
    }

    private nonisolated static func normalizedWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}

enum ConversationEndPhraseMatcher {
    /// Short replies that mean "I'm done" in English or Indonesian. Only the
    /// WHOLE utterance counts, so "sudah buka whatsapp" is still a command.
    nonisolated static let conversationEndingPhrases: Set<String> = [
        "that's all", "thats all", "that is all", "no", "nope", "nothing", "nothing else",
        "no thanks", "no thank you", "thanks", "thank you", "stop", "bye", "goodbye", "done",
        "sudah", "udah", "sudah itu saja", "itu saja", "itu aja", "cukup", "tidak", "nggak",
        "gak", "ga", "enggak", "tidak ada", "nggak ada", "makasih", "terima kasih", "selesai"
    ]

    nonisolated static func isConversationEndingPhrase(_ transcript: String) -> Bool {
        let normalizedTranscript = transcript
            .lowercased()
            .replacingOccurrences(of: #"[.,!?]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        // Allow a polite prefix/suffix: "no thanks troll", "oke sudah".
        let withoutFillerWords = normalizedTranscript
            .replacingOccurrences(of: #"^(ok|oke|okay|ya|yeah|um|uh)\s+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+(troll|sir|pak|ya)$"#, with: "", options: .regularExpression)
        return conversationEndingPhrases.contains(withoutFillerWords)
    }
}

enum ScreenContextDecider {
    /// Sending a screenshot makes the local model ~15x slower (measured on an
    /// M3 Pro: 9.2s with a 1280x831 screenshot vs 0.5s without), so only
    /// attach one when the request is about what's on screen.
    nonisolated static let screenReferenceWords: [String] = [
        // English
        "screen", "this", "that", "these", "those", "here", "see", "look", "read",
        "show", "showing", "error", "window", "page", "what is", "what's", "whats",
        "point", "where", "explain", "button", "click", "tab",
        // Indonesian
        "layar", "ini", "itu", "lihat", "liat", "baca", "tampil", "jendela",
        "halaman", "apa ini", "di mana", "dimana", "jelaskan", "tombol", "klik"
    ]

    nonisolated static func requestNeedsScreenshot(_ transcript: String) -> Bool {
        let lowercasedTranscript = transcript.lowercased()
        return screenReferenceWords.contains { screenReferenceWord in
            lowercasedTranscript.range(
                of: #"\b"# + NSRegularExpression.escapedPattern(for: screenReferenceWord) + #"\b"#,
                options: .regularExpression
            ) != nil
        }
    }
}

/// Decides when a hands-free listening turn should end, based only on how
/// the live transcript changes over time.
///
/// State table:
///   no words yet, < noSpeechTimeout            → keep listening
///   no words yet, ≥ noSpeechTimeout            → give up (user said nothing → end conversation)
///   words, last change < silenceAfterSpeech    → keep listening
///   words, last change ≥ silenceAfterSpeech    → submit
///   any,   ≥ maximumTurnDuration               → submit (or give up if no words)
struct EndOfUtteranceDetector {
    enum Decision: Equatable {
        case keepListening
        case submit
        case giveUp
    }

    static let noSpeechTimeoutInSeconds: TimeInterval = 7
    static let silenceAfterSpeechInSeconds: TimeInterval = 1.6
    static let maximumTurnDurationInSeconds: TimeInterval = 30

    private let turnStartTimestamp: TimeInterval
    private var lastTranscriptText = ""
    private var lastTranscriptChangeTimestamp: TimeInterval?

    init(turnStartTimestamp: TimeInterval) {
        self.turnStartTimestamp = turnStartTimestamp
    }

    /// Call regularly (for example every 200ms) with the current live transcript.
    mutating func evaluate(currentTranscript: String, timestamp: TimeInterval) -> Decision {
        let trimmedTranscript = currentTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTranscript != lastTranscriptText {
            lastTranscriptText = trimmedTranscript
            lastTranscriptChangeTimestamp = trimmedTranscript.isEmpty ? nil : timestamp
        }

        let hasHeardWords = !lastTranscriptText.isEmpty
        let elapsedSinceTurnStart = timestamp - turnStartTimestamp

        if elapsedSinceTurnStart >= Self.maximumTurnDurationInSeconds {
            return hasHeardWords ? .submit : .giveUp
        }

        guard hasHeardWords, let lastTranscriptChangeTimestamp else {
            return elapsedSinceTurnStart >= Self.noSpeechTimeoutInSeconds ? .giveUp : .keepListening
        }

        return timestamp - lastTranscriptChangeTimestamp >= Self.silenceAfterSpeechInSeconds
            ? .submit
            : .keepListening
    }
}

/// Controls Troll's reply language policy across voice, cloud, local, and agent loops.
enum TrollLanguagePolicy {
    /// Lock spoken and written agent replies/narrations to English while still
    /// understanding bilingual (English + Indonesian) user input.
    nonisolated static let enforceEnglishOnlyReplies = true

    nonisolated static func shouldReplyInIndonesian(
        detectedLanguageCode: String?,
        englishOnly: Bool = enforceEnglishOnlyReplies
    ) -> Bool {
        guard !englishOnly else { return false }
        return detectedLanguageCode == "id"
    }
}

/// Decides what `do_task` should do when another computer task may already be running.
/// Duplicate identical calls triggered by Gemini Live within `duplicateWindowInSeconds`
/// are silently ignored, while different follow-ups (corrections, cancel button clicks,
/// or updates) replace the stale task immediately.
enum RealtimeTaskDispatchDecision {
    nonisolated enum Action: Equatable, Sendable {
        case startNew
        case startParallel
        case replaceRunning
        case rejectDuplicate
    }

    struct ActiveTaskSnapshot {
        let description: String
        let startedAt: Date
    }

    nonisolated static let duplicateWindowInSeconds: TimeInterval = 5.0

    nonisolated static func normalize(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
    }

    nonisolated static func decide(
        newTask: String,
        replaceRequested: Bool = false,
        allowParallel: Bool = false,
        activeTask: ActiveTaskSnapshot?,
        now: Date = Date()
    ) -> Action {
        guard let activeTask else { return .startNew }
        if replaceRequested { return .replaceRunning }
        let normalizedNew = normalize(newTask)
        let normalizedActive = normalize(activeTask.description)
        if !normalizedNew.isEmpty,
           normalizedNew == normalizedActive,
           now.timeIntervalSince(activeTask.startedAt) < duplicateWindowInSeconds {
            return .rejectDuplicate
        }
        if allowParallel { return .startParallel }
        return .replaceRunning
    }
}

/// Selects the execution endpoint for Realtime `do_task` calls so `.realtime` uses Cloud
/// Claude while `.realtimeLocal` routes tool calling to local Ollama (`qwen3.5:4b-mlx`).
enum TrollRealtimeToolRouting {
    nonisolated static func endpoint(
        for brainMode: TrollBrainMode,
        requiresMultiStep: Bool,
        configuration: TrollConfiguration
    ) -> AgentEndpoint {
        if brainMode.usesLocalToolAgent {
            return configuration.localAgentEndpoint
        }
        return requiresMultiStep
            ? configuration.cloudAgentEndpoint
            : configuration.cloudFastEndpoint
    }
}
