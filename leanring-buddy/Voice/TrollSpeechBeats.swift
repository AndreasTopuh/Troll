//
//  TrollSpeechBeats.swift
//  leanring-buddy
//
//  Splits spoken responses into conversational beats (matching /papan's voice
//  beat architecture), attaches accurate Fish Audio expression tags per beat,
//  and strips expression tags cleanly for UI display and non-Fish fallbacks.
//

import Foundation

enum TrollSpeechBeats {
    static let lookaheadCount = 3
    static let beatGapNanoseconds: UInt64 = 180_000_000
    static let minimumBeatWords = 8
    static let maximumBeatWords = 34

    struct SpeechBeat: Equatable, Sendable {
        let taggedText: String
        let cleanText: String
    }

    static let supportedEmotionTags: Set<String> = [
        // Reaction
        "thoughtful", "surprised", "confused", "interested", "slightly laughing",
        // Processing
        "realizing", "evaluating", "acknowledging", "clarifying", "recognizing",
        // Intent & warmth
        "happy", "excited", "impressed", "appreciative", "encouraging",
        "reassuring", "gently correcting", "careful", "curious", "explaining", "guiding",
        // Natural warm synonyms LLMs may emit
        "warmly", "relieved", "gentle", "softly", "concerned", "calm",
        "empathetic", "cheerful", "playful"
    ]

    private static let nonSplittingAbbreviations: Set<String> = [
        "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "no", "fig",
        "e.g", "i.e", "etc", "vs", "pak", "bu", "sdr", "hlm", "approx"
    ]

    private static let sentenceBoundaryDelimiters = [", ", "; ", ": ", " — ", " – ", " - "]

    // MARK: - Public API

    /// Removes Fish Audio expression tags (`[happy]`, `[thoughtful]`, `[gently correcting]`,
    /// etc.) while keeping markdown links `[label](url)`, array indexing (`arr[i]`),
    /// coordinates (`[POINT:...]`), and uppercase/bracket notes (`[The PDF]`).
    static func stripVoiceTags(_ text: String) -> String {
        guard text.contains("[") else {
            return collapseExtraWhitespace(text)
        }

        var output = ""
        let characters = Array(text)
        var index = 0

        while index < characters.count {
            let current = characters[index]
            if current == "[",
               let closeOffset = characters[index...].dropFirst().firstIndex(of: "]") {
                let innerCharacters = Array(characters[(index + 1)..<closeOffset])
                let innerString = String(innerCharacters)
                let precededByIdentifier = index > 0 && isIdentifierCharacter(characters[index - 1])
                let nextIndex = closeOffset + 1
                let followedByParen = nextIndex < characters.count && characters[nextIndex] == "("

                if !precededByIdentifier,
                   !followedByParen,
                   isVoiceExpressionTag(innerString) {
                    index = nextIndex
                    continue
                }
            }

            output.append(current)
            index += 1
        }

        return cleanPunctuationSpacing(collapseExtraWhitespace(output))
    }

    /// Splits `rawText` into speakable beats (`8..34` non-tag words per beat when
    /// possible), merging a tiny trailing fragment into the previous beat so the
    /// closing phrase flows naturally.
    static func chunkForSpeech(_ rawText: String) -> [String] {
        let normalized = collapseExtraWhitespace(rawText)
        guard !normalized.isEmpty else { return [] }

        let sentences = splitIntoSentences(normalized)
        var rawBeats: [String] = []
        var buffer = ""

        for sentence in sentences {
            let trimmedSentence = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSentence.isEmpty else { continue }

            let candidate = buffer.isEmpty ? trimmedSentence : "\(buffer) \(trimmedSentence)"
            if wordCountExcludingTags(candidate) <= maximumBeatWords {
                buffer = candidate
                if wordCountExcludingTags(buffer) >= minimumBeatWords {
                    rawBeats.append(buffer)
                    buffer = ""
                }
            } else {
                if !buffer.isEmpty {
                    rawBeats.append(buffer)
                    buffer = ""
                }
                if wordCountExcludingTags(trimmedSentence) <= maximumBeatWords {
                    buffer = trimmedSentence
                    if wordCountExcludingTags(buffer) >= minimumBeatWords {
                        rawBeats.append(buffer)
                        buffer = ""
                    }
                } else {
                    let subParts = splitLongSentence(trimmedSentence, maxWords: maximumBeatWords)
                    if let last = subParts.last, wordCountExcludingTags(last) < minimumBeatWords {
                        rawBeats.append(contentsOf: subParts.dropLast())
                        buffer = last
                    } else {
                        rawBeats.append(contentsOf: subParts)
                    }
                }
            }
        }

        if !buffer.isEmpty {
            if let previous = rawBeats.last, wordCountExcludingTags(buffer) < minimumBeatWords {
                let combined = "\(previous) \(buffer)"
                if wordCountExcludingTags(combined) <= maximumBeatWords {
                    rawBeats[rawBeats.count - 1] = combined
                } else {
                    rawBeats.append(buffer)
                }
            } else {
                rawBeats.append(buffer)
            }
        }

        return rawBeats
    }

    /// Produces ordered Fish-ready beats. Every beat receives a grounded `[emotion]`
    /// tag matching its actual content, while `cleanText` removes all `[tag]` markers
    /// for UI display and non-Fish TTS fallbacks.
    static func prepareBeats(for rawText: String) -> [SpeechBeat] {
        let chunks = chunkForSpeech(rawText)
        var prepared: [SpeechBeat] = []
        var previousTag: String?

        for (index, chunk) in chunks.enumerated() {
            let cleanChunk = stripVoiceTags(chunk)
            guard !cleanChunk.isEmpty else { continue }

            let taggedChunk: String
            if let existingLeadingTag = leadingVoiceTag(in: chunk) {
                taggedChunk = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
                previousTag = existingLeadingTag
            } else if containsInlineVoiceTag(in: chunk) {
                taggedChunk = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
                previousTag = firstVoiceTag(in: chunk)
            } else {
                let chosenTag = inferEmotionTag(
                    forCleanSentence: cleanChunk,
                    isFirstBeat: index == 0,
                    previousTag: previousTag
                )
                taggedChunk = "[\(chosenTag)] \(cleanChunk)"
                previousTag = chosenTag
            }

            prepared.append(SpeechBeat(taggedText: taggedChunk, cleanText: cleanChunk))
        }

        return prepared
    }

    /// Infers a truthful, context-aligned emotion tag for English or Indonesian
    /// text. Errors/failures never receive `[happy]`; warmth, curiosity, care,
    /// reassurance, and realization are distinguished cleanly.
    static func inferEmotionTag(
        forCleanSentence text: String,
        isFirstBeat: Bool,
        previousTag: String?
    ) -> String {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let words = wordCountExcludingTags(lower)

        // 1. Comfort & reassurance before raw errors so caring advice sounds warm
        if containsAnyPhrase(lower, [
            "don't worry", "no worries", "it's okay", "hang in there", "we'll fix",
            "we can fix", "tenang", "nggak apa", "tidak apa", "jangan khawatir",
            "bisa kita bereskan", "pelan-pelan", "i'm right here", "aku bantu", "saya bantu"
        ]) {
            return "reassuring"
        }

        // 2. Problems, errors, permissions, or cautions
        if containsAnyPhrase(lower, [
            "sorry", "apologize", "maaf", "error", "failed", "fail", "gagal",
            "crash", "broken", "rusak", "masalah", "problem", "issue", "stuck",
            "warning", "careful", "watch out", "hati-hati", "peringatan",
            "terkendala", "permission", "izin", "unable", "tidak bisa", "nggak bisa"
        ]) {
            return "careful"
        }

        // 3. Gentle correction / contrast
        if containsAnyPhrase(lower, [
            "actually", "wait,", "on second thought", "rather than", "instead of",
            "sebenarnya", "tunggu,", "kurang tepat", "bukan itu", "sebaliknya"
        ]) {
            return "gently correcting"
        }

        // 4. Discovery / realization
        if containsAnyPhrase(lower, [
            "aha", "oh!", "oh,", "found it", "ketemu", "ternyata", "spotted",
            "look at", "lihat deh", "whoa", "interesting", "menarik"
        ]) {
            return lower.contains("whoa") || lower.contains("!") ? "surprised" : "realizing"
        }

        // 5. Question / curiosity
        if lower.hasSuffix("?") || containsAnyPhrase(lower, [
            "apakah", "gimana", "bagaimana", "kenapa", "mengapa", "mau saya",
            "would you", "shall i", "want me to", "do you want", "should we"
        ]) {
            return "curious"
        }

        // 6. Inspecting / analyzing
        if containsAnyPhrase(lower, [
            "checking", "looking at", "reading", "analyzing", "thinking",
            "sedang cek", "lagi cek", "memeriksa", "melihat", "membaca", "menganalisis"
        ]) {
            return "evaluating"
        }

        // 7. Gratitude / appreciation
        if containsAnyPhrase(lower, [
            "thank", "glad to help", "you're welcome", "terima kasih",
            "makasih", "sama-sama", "senang bisa"
        ]) {
            return "appreciative"
        }

        // 8. Encouragement
        if containsAnyPhrase(lower, [
            "semangat", "kamu bisa", "you've got", "well done", "nice work",
            "good job", "keep going", "keren banget"
        ]) {
            return "encouraging"
        }

        // 9. Warm success / greeting
        if containsAnyPhrase(lower, [
            "berhasil", "selesai", "beres", "mantap", "done", "all set",
            "completed", "finished", "awesome", "great", "perfect",
            "halo", "hai", "hello", "hey", "good morning", "selamat pagi",
            "selamat siang", "selamat sore", "selamat malam"
        ]) {
            return "happy"
        }

        // 10. Explaining / walkthrough
        if containsAnyPhrase(lower, [
            "because", "here's", "means", "step ", "first,", "next,",
            "karena", "artinya", "langkah", "caranya", "jadi,", "pertama", "selanjutnya"
        ]) {
            return previousTag == "explaining" ? "guiding" : "explaining"
        }

        // Neutral contextual rotation so consecutive beats never feel repetitive
        if isFirstBeat && words <= 12 {
            return "acknowledging"
        }
        return previousTag == "thoughtful" ? "explaining" : "thoughtful"
    }

    // MARK: - Internals

    private static func isVoiceExpressionTag(_ rawInner: String) -> Bool {
        let trimmed = rawInner.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 30 else { return false }
        if supportedEmotionTags.contains(trimmed) { return true }
        // Reject uppercase letters, digits, colons, or punctuation so [POINT:...],
        // [The PDF], [Timer], and arr[0] are never treated as emotion tags.
        let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 1 && parts.count <= 3 else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z") || scalar == " " || scalar == "-"
        }
    }

    private static func leadingVoiceTag(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("["),
              let closeIndex = trimmed.firstIndex(of: "]") else { return nil }
        let inner = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIndex])
        return isVoiceExpressionTag(inner) ? inner.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    private static func firstVoiceTag(in text: String) -> String? {
        let chars = Array(text)
        for index in chars.indices where chars[index] == "[" {
            if let closeOffset = chars[index...].dropFirst().firstIndex(of: "]") {
                let inner = String(chars[(index + 1)..<closeOffset])
                let precededById = index > 0 && isIdentifierCharacter(chars[index - 1])
                if !precededById && isVoiceExpressionTag(inner) {
                    return inner.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
        return nil
    }

    private static func containsInlineVoiceTag(in text: String) -> Bool {
        firstVoiceTag(in: text) != nil
    }

    private static func splitIntoSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        let chars = Array(text)
        var currentStart = 0
        var bracketDepth = 0
        var index = 0

        while index < chars.count {
            let ch = chars[index]
            if ch == "[" {
                bracketDepth += 1
            } else if ch == "]" && bracketDepth > 0 {
                bracketDepth -= 1
            } else if bracketDepth == 0 && (ch == "." || ch == "!" || ch == "?") {
                // Skip decimal numbers (e.g., 3.5) and mid-ellipsis dots (...)
                let nextIndex = index + 1
                if ch == "." {
                    let prevIsDigit = index > 0 && chars[index - 1].isNumber
                    let nextIsDigit = nextIndex < chars.count && chars[nextIndex].isNumber
                    let nextIsDot = nextIndex < chars.count && chars[nextIndex] == "."
                    if (prevIsDigit && nextIsDigit) || nextIsDot {
                        index += 1
                        continue
                    }
                    if endsWithAbbreviation(chars: chars, dotIndex: index) {
                        index += 1
                        continue
                    }
                }

                // Step over trailing quotes/closing brackets right after sentence punctuation
                var scan = nextIndex
                while scan < chars.count && ["\"", "'", "”", "’", ")"].contains(chars[scan]) {
                    scan += 1
                }

                if scan < chars.count && chars[scan].isWhitespace {
                    let candidate = String(chars[currentStart..<scan]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !candidate.isEmpty {
                        sentences.append(candidate)
                    }
                    while scan < chars.count && chars[scan].isWhitespace {
                        scan += 1
                    }
                    currentStart = scan
                    index = scan
                    continue
                }
            }
            index += 1
        }

        if currentStart < chars.count {
            let tail = String(chars[currentStart..<chars.count]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                sentences.append(tail)
            }
        }

        return sentences
    }

    private static func endsWithAbbreviation(chars: [Character], dotIndex: Int) -> Bool {
        var start = dotIndex
        while start > 0 {
            let prev = chars[start - 1]
            if prev.isLetter || prev == "." {
                start -= 1
            } else {
                break
            }
        }
        let token = String(chars[start..<dotIndex]).lowercased()
        if nonSplittingAbbreviations.contains(token) { return true }
        // Single uppercase initial like "J." or multi-dot initial like "U.S."
        if token.count == 1 && chars[start].isUppercase { return true }
        return false
    }

    private static func splitLongSentence(_ sentence: String, maxWords: Int) -> [String] {
        guard wordCountExcludingTags(sentence) > maxWords else {
            return [sentence]
        }

        // Try natural pause punctuation near the middle
        var bestSplitOffset: String.Index?
        var bestDistanceFromMid = Int.max
        let midpoint = sentence.count / 2

        for delimiter in sentenceBoundaryDelimiters {
            var searchStart = sentence.startIndex
            while let range = sentence.range(of: delimiter, range: searchStart..<sentence.endIndex) {
                let offset = sentence.distance(from: sentence.startIndex, to: range.upperBound)
                let left = String(sentence[..<range.upperBound])
                let right = String(sentence[range.upperBound...])
                let leftWords = wordCountExcludingTags(left)
                let rightWords = wordCountExcludingTags(right)
                let dist = abs(offset - midpoint)
                if leftWords >= 4 && rightWords >= 4 && dist < bestDistanceFromMid {
                    bestDistanceFromMid = dist
                    bestSplitOffset = range.upperBound
                }
                searchStart = range.upperBound
            }
        }

        if let splitIndex = bestSplitOffset {
            let left = String(sentence[..<splitIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(sentence[splitIndex...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return splitLongSentence(left, maxWords: maxWords) + splitLongSentence(right, maxWords: maxWords)
        }

        // Last resort: hard split every `maxWords` non-tag words
        let tokens = sentence.split(whereSeparator: \.isWhitespace).map(String.init)
        var result: [String] = []
        var chunkTokens: [String] = []
        var currentWords = 0

        for token in tokens {
            let isTag = token.hasPrefix("[") && token.hasSuffix("]") && isVoiceExpressionTag(String(token.dropFirst().dropLast()))
            if !isTag && currentWords >= maxWords && !chunkTokens.isEmpty {
                result.append(chunkTokens.joined(separator: " "))
                chunkTokens = [token]
                currentWords = 1
            } else {
                chunkTokens.append(token)
                if !isTag { currentWords += 1 }
            }
        }
        if !chunkTokens.isEmpty {
            result.append(chunkTokens.joined(separator: " "))
        }
        return result
    }

    private static func wordCountExcludingTags(_ text: String) -> Int {
        stripVoiceTags(text)
            .split(whereSeparator: \.isWhitespace)
            .count
    }

    private static func containsAnyPhrase(_ haystack: String, _ phrases: [String]) -> Bool {
        phrases.contains { haystack.contains($0) }
    }

    private static func isIdentifierCharacter(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber || ch == "_"
    }

    private static func collapseExtraWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func cleanPunctuationSpacing(_ text: String) -> String {
        var result = text
        for punctuation in [".", ",", "!", "?", ";", ":"] {
            result = result.replacingOccurrences(of: " \(punctuation)", with: punctuation)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
