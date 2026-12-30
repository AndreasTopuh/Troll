//
//  TrollAgentLogic.swift
//  leanring-buddy
//
//  Pure, unit-tested decisions for the agent:
//    - TaskRouter: does a request need the multi-step agent, or can the quick
//      local brain handle it ("open WhatsApp", questions)?
//    - ShellCommandSafety: is a shell command risky enough to ask the user
//      first (delete, git push, sudo, overwrite, ...)?
//    - TrollToolChain: how the tool calls of one model turn run — reading
//      tools together, a chain of actions in order, stopping at a failure.
//

import CoreGraphics
import Foundation

enum TaskRouter {
    /// Words that signal work across apps/files or several steps. The quick
    /// brain handles everything else (instant, free, local).
    nonisolated static let multiStepSignalPatterns: [String] = [
        // places / things that need real navigation
        #"\bprojects?\b"#, #"\bproyek\b"#, #"\bfiles?\b"#, #"\bfolders?\b"#, #"\bfile\b"#, #"\.env\b"#, #"\benv\b"#,
        #"\bsource\b"#, #"\bsrc\b"#, #"\bcode\b"#, #"\bkode\b"#, #"\bterminal\b"#, #"\brepo\b"#, #"\bgit\b"#, #"\bgithub\b"#,
        #"\bvs ?code\b"#, #"\bvisual studio\b"#, #"\bantigravity\b"#, #"\bcursor\b"#, #"\bxcode\b"#,
        // multi-step connectors
        #"\band then\b"#, #"\bthen\b"#, #"\bafter that\b"#, #"\blalu\b"#, #"\bterus\b"#, #"\bkemudian\b"#, #"\bsetelah itu\b"#,
        #"\band (open|go|send|type|write|search|click|chat|reply|tell|prompt|ask|copy|paste|change|edit)\b"#,
        #"\bdan (buka|kirim|ketik|tulis|cari|klik|chat|balas|ganti|ubah|edit|salin|tempel)\b"#,
        // actions that need reading/changing real content
        #"\bprompt\b"#, #"\breport\b"#, #"\blapor(kan)?\b"#, #"\bchange\b"#, #"\bganti\b"#, #"\bubah\b"#, #"\bedit\b"#,
        #"\bcopy\b"#, #"\bpaste\b"#, #"\bsalin\b"#, #"\btempel\b"#, #"\bsearch\b"#, #"\bcari\b"#, #"\bdownload\b"#,
        #"\bsend\b"#, #"\bkirim\b"#, #"\breply\b"#, #"\bbalas\b"#, #"\bchat\b"#, #"\bemail\b"#, #"\bmessage\b"#, #"\bpesan\b"#,
        #"\bclick\b"#, #"\bklik\b"#, #"\binstall\b"#, #"\brun\b"#, #"\bjalankan\b"#
    ]

    nonisolated static func requiresMultiStepAgent(_ transcript: String) -> Bool {
        let lowercasedTranscript = transcript.lowercased()
        return multiStepSignalPatterns.contains { signalPattern in
            lowercasedTranscript.range(of: signalPattern, options: .regularExpression) != nil
        }
    }
}

enum ShellCommandSafety {
    /// (pattern, plain-language reason) — reason is spoken to the user.
    nonisolated static let riskyCommandPatterns: [(pattern: String, reason: String)] = [
        (#"(^|[\s;&|(])rm\s"#, "delete files"),
        (#"(^|[\s;&|(])rmdir\b"#, "delete a folder"),
        (#"(^|[\s;&|(])trash\s"#, "move files to the trash"),
        (#"(^|[\s;&|(])mv\s"#, "move or rename files"),
        (#"(^|[\s;&|(])sudo\b"#, "run a command as administrator"),
        (#"git\s+push\b"#, "push code to GitHub"),
        (#"git\s+reset\s+--hard\b"#, "throw away code changes"),
        (#"git\s+clean\b"#, "delete untracked files"),
        (#"git\s+(checkout|restore)\s+(--\s|\.)"#, "throw away code changes"),
        (#"(^|[\s;&|(])(kill|killall|pkill)\b"#, "force-quit programs"),
        (#"(^|[\s;&|(])(shutdown|reboot|halt)\b"#, "shut down or restart the Mac"),
        (#"(^|[\s;&|(])dd\s"#, "write raw disk data"),
        (#"\bdiskutil\b"#, "change disks"),
        (#"(curl|wget)[^|]*\|\s*(ba|z)?sh\b"#, "download and run a script from the internet"),
        (#"\bchmod\s+-R\b|\bchown\b"#, "change file permissions"),
        (#"\blaunchctl\b"#, "change background services"),
        (#"\bdefaults\s+(write|delete)\b"#, "change system settings"),
        (#"\bosascript\b"#, "control other apps with a script"),
        (#"\b(npm|yarn|pnpm)\s+publish\b"#, "publish a package"),
        (#"\b(brew|pip3?|npm)\s+(uninstall|remove)\b"#, "uninstall software"),
        // a single '>' (not '>>', not '2>&1') replaces a file's whole content
        (#"(?<![>&0-9])>(?![>&])"#, "overwrite a file")
    ]

    /// Returns why a command is risky, or nil when it can run without asking.
    nonisolated static func riskReason(forShellCommand shellCommand: String) -> String? {
        for riskyCommandPattern in riskyCommandPatterns
        where shellCommand.range(of: riskyCommandPattern.pattern, options: .regularExpression) != nil {
            return riskyCommandPattern.reason
        }
        return nil
    }
}

enum PermissionAnswerParser {
    enum SpokenAnswer: Equatable {
        case yes
        case no
        case unclear
    }

    nonisolated static let yesPhrases: [String] = [
        "yes", "yeah", "yep", "yup", "sure", "ok", "okay", "go", "go ahead", "do it", "send it", "send", "please do", "confirm", "approved",
        "ya", "iya", "iyah", "boleh", "lanjut", "lanjutkan", "oke", "gas", "kirim", "silakan", "betul", "setuju"
    ]
    nonisolated static let noPhrases: [String] = [
        "no", "nope", "don't", "do not", "stop", "cancel", "wait", "never mind", "nevermind", "not now", "later", "not yet",
        "tidak", "jangan", "nggak", "ngga", "gak", "ga", "enggak", "batal", "tunggu", "stop dulu", "nanti", "belum"
    ]

    /// "No" wins over "yes" when both appear ("yes, no wait") — never act on doubt.
    nonisolated static func interpret(_ spokenAnswer: String) -> SpokenAnswer {
        let normalizedAnswer = " " + spokenAnswer
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: #"[.,!?]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces) + " "
        func containsPhrase(_ phrase: String) -> Bool { normalizedAnswer.contains(" \(phrase) ") }
        if noPhrases.contains(where: containsPhrase) { return .no }
        if yesPhrases.contains(where: containsPhrase) { return .yes }
        return .unclear
    }
}

/// How the tool calls of ONE model turn are run.
///
/// Measured 2026-11-16 (troll.log 10:59): sending one WhatsApp message took
/// 9 model turns and 25.1 s, 21.8 s of it the model deciding the next single
/// action. When the next steps are predictable (a named field, Enter to
/// send), the model may now send them as one chain: they run one after
/// another in its order, and the first failure stops the rest — so nothing is
/// typed into the wrong place after a click that missed. Turns that only read
/// still run all at once.
nonisolated enum TrollToolChain {
    enum Plan: Equatable {
        /// Every call only reads: run them at the same time.
        case allAtOnce
        /// A call acts on the screen or the Mac: one after another, in order.
        case inOrderStoppingAtFirstFailure
    }

    static func plan(toolNames: [String], isReadOnly: (String) -> Bool) -> Plan {
        toolNames.allSatisfy(isReadOnly) ? .allAtOnce : .inOrderStoppingAtFirstFailure
    }

    /// Results that mean the step did not happen (an error, a "no" from the
    /// user, a cancelled task, a browser window or calendar that could not be
    /// reached) — later steps of the chain must not build on it.
    static let failurePrefixes = [
        "Error", "The user said NO", "The user DENIED", "Cancelled",
        "Could not", "Couldn't", "No calendar access", "No reminders access"
    ]

    static func isFailure(resultText: String) -> Bool {
        let trimmedResult = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        return failurePrefixes.contains { trimmedResult.hasPrefix($0) }
    }

    static func skippedResultText(failedToolName: String) -> String {
        "Skipped: \(failedToolName) earlier in this turn did not work, so this step was not run. Look at the screen and decide again."
    }

    /// `finish` reports what happened, so in a turn that also changes the
    /// screen it has to wait for the next turn — after the change was seen.
    static func mustWaitWithFinish(toolNames: [String], changesTheScreen: (String) -> Bool) -> Bool {
        toolNames.count > 1 && toolNames.contains("finish") && toolNames.contains(where: changesTheScreen)
    }

    static let finishMustWaitResultText = "Not yet: call finish alone in your next turn, after you have looked at the result of the actions above."

    /// Runs `count` calls one after another; after the first failure the
    /// remaining calls are not run but get `skippedAfterFailure(skipped, failed)`.
    static func runInOrderStoppingAtFirstFailure<Outcome>(
        count: Int,
        run: (Int) async -> Outcome,
        isFailure: (Outcome) -> Bool,
        skippedAfterFailure: (_ skippedIndex: Int, _ failedIndex: Int) -> Outcome
    ) async -> [Outcome] {
        var outcomes: [Outcome] = []
        var failedIndex: Int?
        for callIndex in 0..<count {
            if let failedIndex {
                outcomes.append(skippedAfterFailure(callIndex, failedIndex))
                continue
            }
            let outcome = await run(callIndex)
            outcomes.append(outcome)
            if isFailure(outcome) {
                failedIndex = callIndex
            }
        }
        return outcomes
    }
}

/// A request that is ONE clear everyday action ("open WhatsApp", "tutup
/// Pulse", "volume 30", "next song") runs directly, without a model step.
/// Measured 2026-11-18: model time was 91–95 % of a task (2.4–17 s per step),
/// while the action itself takes well under a second. Anything longer,
/// compound ("… and send …") or unclear returns nil and goes to the agent.
/// Whether the app really exists / runs is checked when it runs (TrollAgent).
nonisolated enum TrollFastCommand: Equatable {
    case openApp(applicationName: String)
    case quitApp(applicationName: String)
    case setVolume(percent: Int)
    /// A TrollSystemTools.pressMediaKey action: play_pause, next, previous,
    /// volume_up, volume_down, mute.
    case mediaKey(action: String, times: Int)

    /// Polite words around a command: "hi Troll, could you open WhatsApp please".
    static let leadingFillerPattern = #"^(?:(?:hi|hey|hai|halo|hello|ok|okay|oke)[\s,]+troll[\s,!.]*|troll[\s,!.]+|(?:please|tolong|coba|can you|could you|would you|bisa|bisakah|minta|pls)\s+)"#
    static let trailingFillerPattern = #"(?:[\s,]+(?:please|pls|dong|ya|yah|sir|pak|for me|untuk saya|buat saya|sekarang|now|on (?:the |my )?mac|di mac)|[\s.!?]+)$"#
    /// Signs of more than one action or a condition — those go to the agent.
    /// (Commas need no rule here: an app name never contains one.)
    static let compoundPattern = #"[;]|\b(?:and|then|after|afterwards|also|while|if|dan|lalu|terus|kemudian|habis|setelah|sambil|sesudah|kalau|jika)\b"#

    static func parse(_ request: String) -> TrollFastCommand? {
        var command = request.trimmingCharacters(in: .whitespacesAndNewlines)
        // Fillers can stack ("hi Troll, please open X please"): strip until stable.
        for _ in 0..<4 {
            let before = command
            command = command.replacingOccurrences(of: leadingFillerPattern, with: "", options: [.regularExpression, .caseInsensitive])
            command = command.replacingOccurrences(of: trailingFillerPattern, with: "", options: [.regularExpression, .caseInsensitive])
            command = command.trimmingCharacters(in: .whitespacesAndNewlines)
            if command == before { break }
        }
        guard !command.isEmpty,
              command.range(of: compoundPattern, options: [.regularExpression, .caseInsensitive]) == nil else { return nil }

        if let mediaCommand = mediaCommand(command.lowercased()) { return mediaCommand }
        if let applicationName = applicationName(in: command, verbsPattern: #"open|launch|start|buka|bukain|bukakan|jalankan"#) {
            return .openApp(applicationName: applicationName)
        }
        if let applicationName = applicationName(in: command, verbsPattern: #"quit|close|exit|tutup|tutupin|keluar dari|keluar"#) {
            return .quitApp(applicationName: applicationName)
        }
        return nil
    }

    /// "<verb> [the] [app] <Name> [app]" → "Name" (1–3 words, as the user wrote it).
    private static func applicationName(in command: String, verbsPattern: String) -> String? {
        let pattern = #"^(?:"# + verbsPattern + #")\s+(?:the\s+)?(?:app\s+|application\s+|aplikasi\s+)?(.+?)(?:\s+(?:app|application|aplikasi))?$"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let nameRange = Range(match.range(at: 1), in: command) else { return nil }
        let applicationName = String(command[nameRange]).trimmingCharacters(in: .whitespaces)
        let nameWords = applicationName.lowercased().split(separator: " ").map(String.init)
        // Things that are not an app: those need the agent (a file, a tab, a site, Troll's own camera…).
        let notAnAppWords: Set<String> = [
            "file", "files", "folder", "tab", "tabs", "window", "windows", "jendela", "url", "link", "website", "site",
            "web", "page", "halaman", "new", "baru", "my", "saya", "camera", "kamera", "from", "in", "at", "on", "with",
            "to", "for", "di", "dari", "ke", "untuk", "yang", "this", "that", "ini", "itu", "it", "semua", "all"
        ]
        guard (1...3).contains(nameWords.count),
              !nameWords.contains(where: { notAnAppWords.contains($0) }),
              applicationName.range(of: #"^[\p{L}\p{N}][\p{L}\p{N} .&+'-]*$"#, options: .regularExpression) != nil,
              !applicationName.contains("/"), !applicationName.lowercased().contains(".com") else { return nil }
        return applicationName
    }

    /// Volume and music keys — whole-sentence matches only.
    private static func mediaCommand(_ lowercasedCommand: String) -> TrollFastCommand? {
        func matches(_ pattern: String) -> Bool {
            lowercasedCommand.range(of: "^(?:" + pattern + ")$", options: .regularExpression) != nil
        }
        let volumeNumberPattern = #"^(?:set\s+)?(?:the\s+)?(?:volume|suara|volume suara)\s+(?:to\s+|ke\s+|jadi\s+|at\s+)?(\d{1,3})\s*(?:%|percent|persen)?$"#
        if let regex = try? NSRegularExpression(pattern: volumeNumberPattern),
           let match = regex.firstMatch(in: lowercasedCommand, range: NSRange(lowercasedCommand.startIndex..., in: lowercasedCommand)),
           let numberRange = Range(match.range(at: 1), in: lowercasedCommand),
           let percent = Int(lowercasedCommand[numberRange]) {
            return .setVolume(percent: min(100, max(0, percent)))
        }
        // Each volume key press is one of 16 steps (~6 %); two feel like "a bit louder".
        if matches(#"(?:turn\s+)?(?:the\s+)?(?:volume|suara)\s+(?:up|naik|naikin|naikkan|keras|kerasin)|louder|naikkan (?:volume|suara)|naikin (?:volume|suara)|keraskan (?:volume|suara)|besarkan (?:volume|suara)|turn (?:the )?volume up"#) {
            return .mediaKey(action: "volume_up", times: 2)
        }
        if matches(#"(?:turn\s+)?(?:the\s+)?(?:volume|suara)\s+(?:down|turun|turunin|turunkan|kecil|kecilin)|quieter|softer|turunkan (?:volume|suara)|turunin (?:volume|suara)|kecilkan (?:volume|suara)|pelankan (?:volume|suara)|turn (?:the )?volume down"#) {
            return .mediaKey(action: "volume_down", times: 2)
        }
        if matches(#"(?:mute|unmute|bisukan|senyapkan)(?:\s+(?:the\s+)?(?:sound|volume|audio|suara))?"#) {
            return .mediaKey(action: "mute", times: 1)
        }
        // No bare "stop": that word stops Troll itself.
        if matches(#"(?:pause|play|resume)(?:\s+(?:the\s+)?(?:music|song|video|track|lagu|musik))?|(?:putar|jeda|pause|lanjutkan)\s+(?:lagu|musik|music|video)"#) {
            return .mediaKey(action: "play_pause", times: 1)
        }
        if matches(#"(?:next|skip)(?:\s+(?:the\s+)?(?:song|track|lagu))?|(?:lagu|track)\s+(?:berikutnya|selanjutnya)|ganti lagu"#) {
            return .mediaKey(action: "next", times: 1)
        }
        if matches(#"(?:previous|prev|last)\s+(?:song|track)|previous|(?:lagu|track)\s+sebelumnya"#) {
            return .mediaKey(action: "previous", times: 1)
        }
        return nil
    }
}

/// Hermes (e.g. the user writing from Telegram) calls Troll's tools one by one
/// over MCP, outside Troll's own chain that stops at the first failure. On
/// 2026-11-19 16:21 a click failed ("Take a screenshot first…"), Hermes still
/// typed "okk" and pressed Return — into whatever app was in front — and then
/// reported "Done". Keyboard input right after a failed attempt to aim (click,
/// focus a field, open an app or page) is refused until an aim succeeds.
nonisolated struct TrollBridgeKeyboardGuard {
    static let keyboardToolNames: Set<String> = ["type_text", "paste_text", "press_keys"]
    /// Tools that decide where the next keys land.
    static let aimingToolNames: Set<String> = [
        "click", "click_ui_element", "set_text_field", "open_app", "open_url", "open_path",
        "switch_browser_tab", "open_browser_window", "drag"
    ]
    /// A failed aim older than this no longer blocks: a new request has started.
    static let failedAimMemoryInSeconds: TimeInterval = 120

    private(set) var failedAimToolName: String?
    private(set) var failedAimDate: Date?

    /// The text to return instead of running `toolName`, or nil to run it.
    func refusalText(forToolNamed toolName: String, at date: Date) -> String? {
        guard Self.keyboardToolNames.contains(toolName),
              let failedAimToolName, let failedAimDate,
              date.timeIntervalSince(failedAimDate) <= Self.failedAimMemoryInSeconds else { return nil }
        return "Error: \(toolName) was NOT run — the last \(failedAimToolName) failed, so the keys would go to whatever app is in front. Take a screenshot, aim again (click_ui_element or click), and type only after that worked. Do not tell the user it was sent."
    }

    mutating func record(toolName: String, resultText: String, at date: Date) {
        guard Self.aimingToolNames.contains(toolName) else { return }
        if TrollToolChain.isFailure(resultText: resultText) {
            failedAimToolName = toolName
            failedAimDate = date
        } else {
            failedAimToolName = nil
            failedAimDate = nil
        }
    }
}

/// Which installed Ollama model the local brain should use. On 2026-12-22 the
/// .env asked for `qwen3.5:4b-mlx` while only `qwen3.5:4b-q4_K_M` was
/// installed, so every local agent step failed with "model not found" (HTTP
/// 404). The same family with another tag is the same model in another
/// format, so Troll uses it and says so in the log. A different family is
/// never picked silently: it may lack tool calls or vision.
nonisolated enum TrollLocalModelChoice {
    static func modelToUse(configuredModelName: String, installedModelNames: [String]) -> String? {
        if installedModelNames.contains(configuredModelName) { return configuredModelName }
        // Ollama treats a name without a tag as ":latest".
        if !configuredModelName.contains(":"), installedModelNames.contains(configuredModelName + ":latest") {
            return configuredModelName + ":latest"
        }
        let configuredFamily = family(of: configuredModelName)
        return installedModelNames
            .filter { family(of: $0) == configuredFamily }
            .sorted()
            .first
    }

    static func family(of modelName: String) -> String {
        String(modelName.split(separator: ":", maxSplits: 1).first ?? Substring(modelName)).lowercased()
    }
}

/// How Troll's virtual cursor moves while Troll reads and thinks, so it looks
/// at work instead of frozen (user, 2026-12-22: "mouse terlihat seperti
/// bekerja"). Pure geometry in CoreGraphics global coordinates (top-left
/// origin); TrollAgent plays it without waiting, so no task gets slower.
nonisolated enum TrollPointerMotion {
    /// One figure-eight loop while hovering takes this long.
    static let secondsPerHoverLoop = 2.4
    /// 6 points read as standing still on a real screen (probe, 2026-12-22); 12 is visible, still small.
    static let hoverRadius = 12.0
    /// Points per 16 ms frame while travelling (~1,500 points a second).
    static let pointsPerFrame = 25.0

    /// A reading sweep over `area`: three lines, each left to right, inside its
    /// middle (15 % margins), then the resting point a window gets
    /// (centered, a little below the title bar). An area too small to sweep
    /// is only pointed at.
    static func readingPath(over area: CGRect, lineCount: Int = 3) -> [CGPoint] {
        guard area.width >= 80, area.height >= 80, lineCount > 0 else {
            return [CGPoint(x: area.midX, y: area.midY)]
        }
        let readingArea = area.insetBy(dx: area.width * 0.15, dy: area.height * 0.15)
        var path: [CGPoint] = []
        for lineIndex in 0..<lineCount {
            let lineY = readingArea.minY + readingArea.height * (Double(lineIndex) + 0.5) / Double(lineCount)
            path.append(CGPoint(x: readingArea.minX, y: lineY))
            path.append(CGPoint(x: readingArea.maxX, y: lineY))
        }
        path.append(CGPoint(x: area.midX, y: area.minY + min(90, area.height / 3)))
        return path
    }

    /// Where a hovering cursor is after `elapsedSeconds`: a small, slow
    /// figure-eight that never leaves `hoverRadius` and is back at `center`
    /// after each loop.
    static func hoverLocation(around center: CGPoint, elapsedSeconds: Double) -> CGPoint {
        let angle = 2 * Double.pi * elapsedSeconds / secondsPerHoverLoop
        return CGPoint(
            x: center.x + hoverRadius * sin(angle),
            y: center.y + hoverRadius * sin(angle) * cos(angle)
        )
    }

    /// How many 16 ms frames a travel takes: 1 for a nudge, then by distance,
    /// at least 6 (still visible) and at most 60 (about a second).
    static func frameCount(from startLocation: CGPoint, to targetLocation: CGPoint) -> Int {
        let travelDistance = hypot(targetLocation.x - startLocation.x, targetLocation.y - startLocation.y)
        guard travelDistance >= 4 else { return 1 }
        return min(60, max(6, Int(travelDistance / pointsPerFrame)))
    }
}
