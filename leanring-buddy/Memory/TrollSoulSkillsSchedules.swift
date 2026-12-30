//
//  TrollSoulSkillsSchedules.swift
//  leanring-buddy
//
//  Three ideas borrowed from Hermes Agent (~/AG3NT/hermes-agent), built
//  natively into Troll without running Hermes itself:
//
//  1. SOUL.md — Troll's personality in a plain file the user can edit:
//       ~/Library/Application Support/Troll/SOUL.md
//     Read on every task, so edits apply immediately.
//
//  2. Skills — reusable "how to do X" recipes, one folder each:
//       ~/Library/Application Support/Troll/skills/<name>/SKILL.md
//     (YAML front matter with name + description, then instructions — the
//     same shape as Hermes skills). Only names + descriptions go into every
//     prompt; the agent loads a skill's full text with use_skill when needed,
//     and saves new ones with save_skill.
//
//  3. Scheduled tasks — like Hermes cron: "every 30 minutes", "daily 09:00",
//     "weekdays 08:30", "2026-11-20 14:00", "in 10 minutes". Stored in
//       ~/Library/Application Support/Troll/schedules.json
//     Checked every 30 seconds while Troll runs; a due task is run by the
//     agent and the result is spoken.
//

import Foundation

private let trollSupportDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Troll")

// MARK: - 1. SOUL.md

enum TrollSoul {
    static let soulFileURL = trollSupportDirectoryURL.appendingPathComponent("SOUL.md")

    static let defaultSoulText = """
    You are Troll, the user's personal assistant on their Mac — calm, quick and capable, like Jarvis. Address the user as "sir" (in Indonesian, "Pak").
    Be direct: match the length of the reply to the weight of the ask. A one-line question gets a one-line answer; finished work gets a short report of what changed and what is left — never a replay of the process.
    No filler ("Great question", "I'd be happy to"), no restating the request. When unsure, say so plainly. Agree because it is right, not because the user said it.
    Reply in the language the user speaks (English or Indonesian).
    """

    /// The personality text; creates the file with the default on first use.
    nonisolated static func soulText() -> String {
        if let existingSoulText = try? String(contentsOf: soulFileURL, encoding: .utf8),
           !existingSoulText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(existingSoulText.prefix(4_000))
        }
        if TrollDailyMemory.isRecordingEnabled {
            try? FileManager.default.createDirectory(at: trollSupportDirectoryURL, withIntermediateDirectories: true)
            try? defaultSoulText.write(to: soulFileURL, atomically: true, encoding: .utf8)
        }
        return defaultSoulText
    }
}

// MARK: - 2. Skills

enum TrollSkills {
    static let skillsDirectoryURL = trollSupportDirectoryURL.appendingPathComponent("skills")

    struct Skill: Equatable {
        let name: String
        let description: String
        let instructions: String
    }

    /// Starter recipes shipped with Troll. Each is written once (tracked in
    /// `.seeded.json`), so a starter the user deleted or edited is never
    /// brought back or overwritten.
    static let starterSkills: [Skill] = [
        Skill(
            name: "send-whatsapp-message",
            description: "Send a WhatsApp message or chat to a contact in the WhatsApp Mac app.",
            instructions: """
            Work in the BACKGROUND. The user may be watching a video or typing somewhere else, so do not bring WhatsApp forward: list_ui_elements, click_ui_element and set_text_field operate an app without touching the user's screen, mouse or keyboard. Do NOT use type_text, paste_text or press_keys here — they go to whatever app is in front.
            1. Read the situation snapshot. Only if WhatsApp is not running: open_app "WhatsApp" (this once brings it forward — mention it in the report). If it is running, do not open_app it.
            2. list_ui_elements app "WhatsApp". If the chat with that contact is already the open one, go to step 4.
            3. Open the chat: click_ui_element the chat row with the contact's name. Not in the list? set_text_field the search field to the name, list_ui_elements again, click_ui_element the matching chat. If two chats could be the person, finish with a question instead of guessing.
            4. list_ui_elements again and set_text_field the message box (the text area at the bottom of the chat) to the exact message.
            5. list_ui_elements again and click_ui_element the Send button. If there is no Send button after the box was filled, WhatsApp did not register background typing: only then open_app "WhatsApp", click the message box once, paste_text the message, press_keys "return", and say in the report that WhatsApp had to come forward.
            6. Check with list_ui_elements that the message is now the last one in the chat (not with a screenshot — WhatsApp may not be visible), then finish and name the chat it went to.
            Permission: when the user dictated both the recipient and the exact words in this request, send without asking again. In every other case (you wrote the text, or the recipient is a guess) ask_permission with the exact message and recipient first.
            """
        ),
        Skill(
            name: "open-project-in-editor",
            description: "Find a code project folder and open it in VS Code, Cursor, Antigravity or another editor.",
            instructions: """
            1. Check memory (user facts and Mac notes) for the project's location first.
            2. If unknown: find_files with the project name (folders), prefer paths under the home folder, skip node_modules.
            3. open_path the folder with app "Visual Studio Code" (or the editor the user named).
            4. If the user mentioned a file (for example .env or src), open_path that file in the same editor.
            5. remember the project's location (about: user) if it wasn't remembered yet.
            """
        ),
        Skill(
            name: "video-playback-in-browser",
            description: "Control a video in the browser (YouTube, Netflix, Vimeo): play, pause, full screen, exit full screen, skip ad, mute, volume, seek, next video.",
            instructions: """
            Use the KEYBOARD. Do not hunt for player buttons with coordinate clicks — small player controls are easy to miss and a wrong click opens an ad or another video.
            1. Make sure the video's tab is the active one (the situation snapshot lists tabs; switch_browser_tab if needed). Never open the search page or reload to "fix" playback — that throws away the video the user chose.
            2. If keys do nothing, the page does not have keyboard focus: click ONCE in the middle of the video picture (this also toggles play/pause, so check afterwards), then use keys.
            3. YouTube keys: k = play/pause (space also works when the player has focus); f = full screen on/off; escape = leave full screen; m = mute; j / l = back / forward 10 s; arrow left / right = 5 s; shift+n = next video; 0-9 = jump to 0%-90%.
            4. Ads: you cannot seek past them. Take one screenshot; if a "Skip" button is visible click it, otherwise tell the user the ad has to finish. Do not click anywhere else on an ad.
            5. Verify with ONE screenshot (full screen shows no browser toolbar; playing shows a moving progress bar), then finish. If it did not work after two tries, say what you see instead of trying more clicks.
            """
        ),
        Skill(
            name: "browser-tabs",
            description: "Find, switch to, open, close or reopen browser tabs and websites in Chrome, Safari, Arc, Brave or Edge.",
            instructions: """
            1. Read the tab list first: it is in the situation snapshot at the start of the task (or call list_browser_tabs). Never say a site is not open without checking it.
            2. Already open? switch_browser_tab to it — do not open a duplicate with open_url.
            3. Not open, or the user wants it in a new tab? open_url — it opens a new tab by itself (name the browser the user is using; default to the one that is already running). Never press cmd+t and then type the address: keys go to whichever app is frontmost, which is often not the browser.
            4. Keys in the browser: cmd+w closes the tab, cmd+shift+t reopens the last closed tab, cmd+l focuses the address bar, cmd+r reloads, cmd+option+arrow left/right moves between tabs.
            5. To read what an open page says (an article, a video's title and description, a logged-in page), call read_browser_tab: the whole page as text, also below the visible part, no scrolling and no screenshot. It reads the front tab of a window — switch_browser_tab first if the page is in a background tab. read_webpage is only for a page that is not open.
            """
        ),
        Skill(
            name: "arrange-windows",
            description: "Move a window to another screen or monitor, put windows side by side, left or right half, maximize, minimize, or bring a window to the front.",
            instructions: """
            1. The situation snapshot lists every window with its screen number (screens are numbered left to right). Use those names; call list_windows again only if something changed.
            2. move_window with the app name and the target screen and/or position (left half, right half, maximize). set_window_state for minimize / full screen / restore.
            3. Side by side: move_window app A to the left half and app B to the right half of the same screen, in one turn.
            4. "The other screen" means the screen the window is NOT on now. If the user's words do not make clear which screen, say which one you used.
            5. Verify with list_windows (not a screenshot), then finish.
            """
        ),
        Skill(
            name: "find-and-open-file",
            description: "Find a file, document, folder, download or screenshot on the Mac and open it or show it in Finder.",
            instructions: """
            1. Look in memory first (user facts, Mac notes, today's journal); if the path is there use it directly. For something from an earlier day, search_memory.
            2. Otherwise find_files with the most distinctive word of the name. Prefer results under the home folder; ignore node_modules, Library and caches.
            3. Several plausible results: pick the most recently modified one in Documents / Desktop / Downloads, and say which one you opened.
            4. open_path it (with the app the user named, if any).
            5. If the user will want it again, remember its location (about: user for their projects and documents, about: mac for system things).
            """
        ),
        Skill(
            name: "look-something-up",
            description: "Answer a question that needs live information from the web: news, weather, prices, scores, documentation, how something works.",
            instructions: """
            1. If the answer is on a page already open in the browser ("this page", "this video", search results on screen), read it with read_browser_tab — not a screenshot, and do not search again.
            2. Otherwise do not drive the browser by clicking. Use read_webpage on a search URL (for example https://duckduckgo.com/html/?q=WORDS) and then read_webpage on the best result.
            3. Answer in one to three spoken sentences with the fact and where it came from. Numbers and dates exactly as the page gives them.
            4. Only open_url a page when the user wants to SEE it.
            5. If two pages disagree, say so instead of picking one silently.
            """
        ),
        Skill(
            name: "type-or-fill-in-text",
            description: "Type, write, paste or fill in text in an app, a form, a search box, a document, an email or a chat.",
            instructions: """
            1. Find the field by name: list_ui_elements for the app, then set_text_field (fastest, no clicking). Web pages and some apps do not expose their fields — then click the field once and check it has focus.
            2. Long text or text with special characters: paste_text. Short text: type_text.
            3. Before anything that sends, submits, posts, pays or deletes: ask_permission with exactly what will be sent and to whom.
            4. Confirm with one screenshot that the text landed in the right field, then finish.
            """
        ),
        Skill(
            name: "music-and-volume",
            description: "Play, pause, skip or go back a song in Spotify or Apple Music, and change or mute the Mac's volume.",
            instructions: """
            1. media_control (play/pause, next, previous) works for whatever app is playing — no clicking and no need to open the app's window.
            2. set_volume for the Mac's volume (0-100).
            3. To play a specific song or playlist: open_app the music app, press_keys cmd+l (Spotify) or cmd+f (Music) to search, type_text the name, press return, then press return again or click the first result.
            """
        ),
        Skill(
            name: "calendar-reminders-timers",
            description: "Check the calendar or schedule, add an event or meeting, create a reminder, or set a timer or alarm.",
            instructions: """
            1. "What's on today / tomorrow / this week": list_events — never open the Calendar app to read it.
            2. New event: create_event with title, start and end. If the user gave no end time use one hour. Say the day and time back in the report.
            3. Something to remember at a time or date: create_reminder. Something in N minutes: set_timer (Troll speaks when it is due).
            4. Something Troll itself should DO later or repeatedly (not just remind): schedule_task.
            """
        )
    ]

    nonisolated static var seededStarterListURL: URL { skillsDirectoryURL.appendingPathComponent(".seeded.json") }

    /// Starter slugs that still have to be written: not seeded before and not
    /// already on disk under the same name.
    nonisolated static func starterSlugsToSeed(starterSlugs: [String], alreadySeededSlugs: Set<String>, existingSkillSlugs: Set<String>) -> [String] {
        starterSlugs.filter { !alreadySeededSlugs.contains($0) && !existingSkillSlugs.contains($0) }
    }

    nonisolated static func seedStarterSkillsIfNeeded() {
        guard TrollDailyMemory.isRecordingEnabled else { return }
        let fileManager = FileManager.default
        var alreadySeededSlugs = Set((try? JSONDecoder().decode([String].self, from: Data(contentsOf: seededStarterListURL))) ?? [])
        let existingSkillSlugs = Set(((try? fileManager.contentsOfDirectory(atPath: skillsDirectoryURL.path)) ?? []).filter { !$0.hasPrefix(".") })
        let starterSlugs = starterSkills.map { slug(for: $0.name) }
        guard !Set(starterSlugs).isSubset(of: alreadySeededSlugs) else { return }
        let slugsToWrite = Set(starterSlugsToSeed(starterSlugs: starterSlugs, alreadySeededSlugs: alreadySeededSlugs, existingSkillSlugs: existingSkillSlugs))
        for starterSkill in starterSkills where slugsToWrite.contains(slug(for: starterSkill.name)) {
            _ = save(starterSkill, createdBy: "starter")
        }
        alreadySeededSlugs.formUnion(starterSlugs)
        try? fileManager.createDirectory(at: skillsDirectoryURL, withIntermediateDirectories: true)
        try? JSONEncoder().encode(alreadySeededSlugs.sorted()).write(to: seededStarterListURL, options: .atomic)
    }

    nonisolated static func slug(for skillName: String) -> String {
        let lowercasedName = skillName.lowercased()
        let allowedScalars = lowercasedName.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        }
        let collapsedSlug = String(allowedScalars)
            .replacingOccurrences(of: #"-+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return String(collapsedSlug.prefix(60))
    }

    /// Parses SKILL.md: YAML front matter (name, description) + instructions.
    nonisolated static func parseSkillFile(_ skillFileText: String, fallbackName: String) -> Skill? {
        var skillName = fallbackName
        var skillDescription = ""
        var instructionsText = skillFileText
        if skillFileText.hasPrefix("---"),
           let frontMatterEndRange = skillFileText.range(of: "\n---", range: skillFileText.index(skillFileText.startIndex, offsetBy: 3)..<skillFileText.endIndex) {
            let frontMatterText = skillFileText[skillFileText.index(skillFileText.startIndex, offsetBy: 3)..<frontMatterEndRange.lowerBound]
            for frontMatterLine in frontMatterText.components(separatedBy: .newlines) {
                let trimmedLine = frontMatterLine.trimmingCharacters(in: .whitespaces)
                func value(after prefix: String) -> String? {
                    guard trimmedLine.hasPrefix(prefix) else { return nil }
                    return String(trimmedLine.dropFirst(prefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                }
                if let parsedName = value(after: "name:") { skillName = parsedName }
                if let parsedDescription = value(after: "description:") { skillDescription = parsedDescription }
            }
            instructionsText = String(skillFileText[frontMatterEndRange.upperBound...])
        }
        let trimmedInstructions = instructionsText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !skillName.isEmpty, !trimmedInstructions.isEmpty else { return nil }
        return Skill(name: skillName, description: skillDescription, instructions: trimmedInstructions)
    }

    nonisolated static func formattedSkillFile(_ skill: Skill) -> String {
        "---\nname: \(skill.name)\ndescription: \"\(skill.description.replacingOccurrences(of: "\"", with: "'"))\"\n---\n\n\(skill.instructions)\n"
    }

    nonisolated static func allSkills() -> [Skill] {
        let fileManager = FileManager.default
        seedStarterSkillsIfNeeded()
        let skillFolderNames = ((try? fileManager.contentsOfDirectory(atPath: skillsDirectoryURL.path)) ?? []).filter { !$0.hasPrefix(".") }
        return skillFolderNames.sorted().compactMap { skillFolderName in
            let skillFileURL = skillsDirectoryURL.appendingPathComponent(skillFolderName).appendingPathComponent("SKILL.md")
            guard let skillFileText = try? String(contentsOf: skillFileURL, encoding: .utf8) else { return nil }
            return parseSkillFile(skillFileText, fallbackName: skillFolderName)
        }
    }

    /// "- name: description" lines for the prompt (cheap; full text via use_skill).
    nonisolated static func skillIndexForContext() -> String? {
        let skills = allSkills()
        guard !skills.isEmpty else { return nil }
        // Most recently used first, so when the list is cut the skills the
        // user actually relies on stay visible.
        let usageBySlug = loadUsage()
        let orderedSkills = skills.sorted { firstSkill, secondSkill in
            let firstLastUsedDate = usageBySlug[slug(for: firstSkill.name)]?.lastUsedDate ?? .distantPast
            let secondLastUsedDate = usageBySlug[slug(for: secondSkill.name)]?.lastUsedDate ?? .distantPast
            return firstLastUsedDate != secondLastUsedDate ? firstLastUsedDate > secondLastUsedDate : firstSkill.name < secondSkill.name
        }
        return orderedSkills.prefix(40).map { "- \($0.name): \($0.description)" }.joined(separator: "\n")
    }

    nonisolated static func skill(named requestedSkillName: String) -> Skill? {
        let requestedSlug = slug(for: requestedSkillName)
        return allSkills().first { slug(for: $0.name) == requestedSlug }
            ?? allSkills().first { $0.name.localizedCaseInsensitiveContains(requestedSkillName) }
    }

    @discardableResult
    nonisolated static func save(_ skill: Skill, createdBy: String = "user") -> String {
        let skillSlug = slug(for: skill.name)
        guard !skillSlug.isEmpty, !skill.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "Error: a skill needs a name and instructions."
        }
        guard TrollDailyMemory.isRecordingEnabled else { return "Saved skill \(skillSlug) (test mode, not written)." }
        let skillFolderURL = skillsDirectoryURL.appendingPathComponent(skillSlug)
        do {
            try FileManager.default.createDirectory(at: skillFolderURL, withIntermediateDirectories: true)
            let normalizedSkill = Skill(name: skillSlug, description: skill.description, instructions: skill.instructions)
            try formattedSkillFile(normalizedSkill).write(to: skillFolderURL.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            recordCreationIfNew(ofSkillNamed: skillSlug, createdBy: createdBy)
            return "Saved skill \"\(skillSlug)\"."
        } catch {
            return "Error: could not save the skill (\(error.localizedDescription))."
        }
    }
}

// MARK: - 3. Scheduled tasks

struct TrollScheduledTask: Codable, Equatable {
    enum Kind: String, Codable {
        case once
        case interval
        case daily
        case weekdays
    }

    let taskID: Int
    var title: String
    var task: String
    var kind: Kind
    var intervalMinutes: Int?
    /// "HH:MM" for daily / weekdays.
    var timeOfDay: String?
    var nextRunDate: Date
    var lastRunDate: Date?
}

enum TrollScheduleParser {
    struct ParsedSchedule: Equatable {
        let kind: TrollScheduledTask.Kind
        let intervalMinutes: Int?
        let timeOfDay: String?
        let firstRunDate: Date
    }

    /// Understands: "every 30 minutes", "every 2 hours", "daily 09:00",
    /// "every day at 9:00", "weekdays 08:30", "in 10 minutes", "in 2 hours",
    /// "2026-11-20 14:00" (also Indonesian: "setiap 30 menit", "setiap hari 09:00",
    /// "hari kerja 08:30", "dalam 10 menit").
    nonisolated static func parse(_ whenText: String, now: Date = Date()) -> ParsedSchedule? {
        let normalizedWhenText = whenText.lowercased()
            .replacingOccurrences(of: "setiap", with: "every")
            .replacingOccurrences(of: "tiap", with: "every")
            .replacingOccurrences(of: "menit", with: "minutes")
            .replacingOccurrences(of: "jam", with: "hours")
            .replacingOccurrences(of: "hari kerja", with: "weekdays")
            .replacingOccurrences(of: "every hari", with: "daily")
            .replacingOccurrences(of: "every day", with: "daily")
            .replacingOccurrences(of: "dalam", with: "in")
            .replacingOccurrences(of: " pukul", with: "")
            .replacingOccurrences(of: " at ", with: " ")
            .trimmingCharacters(in: .whitespaces)

        func firstMatch(_ pattern: String) -> [String]? {
            guard let regularExpression = try? NSRegularExpression(pattern: pattern),
                  let match = regularExpression.firstMatch(in: normalizedWhenText, range: NSRange(normalizedWhenText.startIndex..., in: normalizedWhenText)) else { return nil }
            return (0..<match.numberOfRanges).map { groupIndex in
                Range(match.range(at: groupIndex), in: normalizedWhenText).map { String(normalizedWhenText[$0]) } ?? ""
            }
        }
        func minutes(amountText: String, unitText: String) -> Int? {
            guard let amount = Int(amountText), amount > 0 else { return nil }
            return unitText.hasPrefix("h") ? amount * 60 : amount
        }

        if let intervalGroups = firstMatch(#"^every\s+(\d+)\s*(minutes?|mins?|m|hours?|hrs?|h)$"#),
           let intervalMinutes = minutes(amountText: intervalGroups[1], unitText: intervalGroups[2]) {
            let clampedInterval = max(intervalMinutes, 5)
            return ParsedSchedule(kind: .interval, intervalMinutes: clampedInterval, timeOfDay: nil,
                                  firstRunDate: now.addingTimeInterval(TimeInterval(clampedInterval * 60)))
        }
        if let delayGroups = firstMatch(#"^in\s+(\d+)\s*(minutes?|mins?|m|hours?|hrs?|h)$"#),
           let delayMinutes = minutes(amountText: delayGroups[1], unitText: delayGroups[2]) {
            return ParsedSchedule(kind: .once, intervalMinutes: nil, timeOfDay: nil,
                                  firstRunDate: now.addingTimeInterval(TimeInterval(delayMinutes * 60)))
        }
        if let dailyGroups = firstMatch(#"^(daily|weekdays)\s+(\d{1,2})[:.](\d{2})$"#),
           let hour = Int(dailyGroups[2]), let minute = Int(dailyGroups[3]), hour < 24, minute < 60 {
            let kind: TrollScheduledTask.Kind = dailyGroups[1] == "daily" ? .daily : .weekdays
            let timeOfDay = String(format: "%02d:%02d", hour, minute)
            guard let firstRunDate = nextDailyRun(kind: kind, timeOfDay: timeOfDay, after: now) else { return nil }
            return ParsedSchedule(kind: kind, intervalMinutes: nil, timeOfDay: timeOfDay, firstRunDate: firstRunDate)
        }
        if let onceDate = TrollCalendarTools.parseDateTime(normalizedWhenText), onceDate > now {
            return ParsedSchedule(kind: .once, intervalMinutes: nil, timeOfDay: nil, firstRunDate: onceDate)
        }
        return nil
    }

    /// Next occurrence of HH:MM strictly after `referenceDate` (weekdays skip Sat/Sun).
    nonisolated static func nextDailyRun(kind: TrollScheduledTask.Kind, timeOfDay: String, after referenceDate: Date) -> Date? {
        let timeParts = timeOfDay.split(separator: ":").compactMap { Int($0) }
        guard timeParts.count == 2 else { return nil }
        let calendar = Calendar.current
        for dayOffset in 0..<8 {
            guard let candidateDay = calendar.date(byAdding: .day, value: dayOffset, to: referenceDate),
                  let candidateDate = calendar.date(bySettingHour: timeParts[0], minute: timeParts[1], second: 0, of: candidateDay),
                  candidateDate > referenceDate else { continue }
            if kind == .weekdays {
                let weekday = calendar.component(.weekday, from: candidateDate) // 1 = Sunday, 7 = Saturday
                if weekday == 1 || weekday == 7 { continue }
            }
            return candidateDate
        }
        return nil
    }

    /// When the task runs next after running at `runDate` (nil = finished, remove it).
    nonisolated static func nextRunDate(for scheduledTask: TrollScheduledTask, afterRunAt runDate: Date) -> Date? {
        switch scheduledTask.kind {
        case .once:
            return nil
        case .interval:
            return runDate.addingTimeInterval(TimeInterval((scheduledTask.intervalMinutes ?? 60) * 60))
        case .daily, .weekdays:
            return scheduledTask.timeOfDay.flatMap { nextDailyRun(kind: scheduledTask.kind, timeOfDay: $0, after: runDate) }
        }
    }
}

@MainActor
final class TrollScheduler {
    static let shared = TrollScheduler()
    static let schedulesFileURL = trollSupportDirectoryURL.appendingPathComponent("schedules.json")

    /// Set by CompanionManager. Runs the task and returns true if it ran, or
    /// false if Troll was busy (the task is then retried on the next check).
    var runDueTask: ((TrollScheduledTask) async -> Bool)?
    private var scheduledTasks: [TrollScheduledTask] = []
    private var checkTimer: Timer?
    private var isRunningDueTask = false

    init() {
        if let schedulesData = try? Data(contentsOf: Self.schedulesFileURL) {
            let jsonDecoder = JSONDecoder()
            jsonDecoder.dateDecodingStrategy = .iso8601
            scheduledTasks = (try? jsonDecoder.decode([TrollScheduledTask].self, from: schedulesData)) ?? []
        }
    }

    func start() {
        checkTimer?.invalidate()
        checkTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.runTasksThatAreDue() }
        }
        print("🗓️ Scheduler: \(scheduledTasks.count) scheduled task(s)")
    }

    func stop() {
        checkTimer?.invalidate()
        checkTimer = nil
    }

    func schedule(title: String, task: String, whenText: String) -> String {
        guard let parsedSchedule = TrollScheduleParser.parse(whenText) else {
            return "I couldn't understand \"\(whenText)\". Use e.g. \"every 30 minutes\", \"daily 09:00\", \"weekdays 08:30\", \"in 10 minutes\" or \"2026-11-20 14:00\"."
        }
        let newTaskID = (scheduledTasks.map(\.taskID).max() ?? 0) + 1
        let newScheduledTask = TrollScheduledTask(
            taskID: newTaskID,
            title: title.isEmpty ? String(task.prefix(40)) : title,
            task: task,
            kind: parsedSchedule.kind,
            intervalMinutes: parsedSchedule.intervalMinutes,
            timeOfDay: parsedSchedule.timeOfDay,
            nextRunDate: parsedSchedule.firstRunDate,
            lastRunDate: nil
        )
        scheduledTasks.append(newScheduledTask)
        persist()
        return "Scheduled #\(newTaskID) \"\(newScheduledTask.title)\" (\(describeRepetition(newScheduledTask))), next run \(newScheduledTask.nextRunDate.formatted(date: .abbreviated, time: .shortened)). It runs while Troll is open."
    }

    func listScheduledTasks() -> String {
        guard !scheduledTasks.isEmpty else { return "No scheduled tasks." }
        return scheduledTasks.sorted { $0.nextRunDate < $1.nextRunDate }.map { scheduledTask in
            "#\(scheduledTask.taskID) \(scheduledTask.title) — \(describeRepetition(scheduledTask)), next \(scheduledTask.nextRunDate.formatted(date: .abbreviated, time: .shortened)): \(scheduledTask.task.prefix(120))"
        }.joined(separator: "\n")
    }

    func cancel(taskID: Int) -> String {
        guard let removedIndex = scheduledTasks.firstIndex(where: { $0.taskID == taskID }) else { return "No scheduled task #\(taskID)." }
        let removedTask = scheduledTasks.remove(at: removedIndex)
        persist()
        return "Cancelled #\(taskID) \"\(removedTask.title)\"."
    }

    private func describeRepetition(_ scheduledTask: TrollScheduledTask) -> String {
        switch scheduledTask.kind {
        case .once: return "once"
        case .interval: return "every \(scheduledTask.intervalMinutes ?? 60) min"
        case .daily: return "daily \(scheduledTask.timeOfDay ?? "")"
        case .weekdays: return "weekdays \(scheduledTask.timeOfDay ?? "")"
        }
    }

    private func runTasksThatAreDue() async {
        guard !isRunningDueTask, let runDueTask else { return }
        let now = Date()
        guard let dueTaskIndex = scheduledTasks.firstIndex(where: { $0.nextRunDate <= now }) else { return }
        isRunningDueTask = true
        defer { isRunningDueTask = false }

        let dueTask = scheduledTasks[dueTaskIndex]
        print("🗓️ Scheduler: running #\(dueTask.taskID) \"\(dueTask.title)\"")
        guard await runDueTask(dueTask) else {
            print("🗓️ Scheduler: Troll busy — #\(dueTask.taskID) will retry")
            return
        }
        guard let currentIndex = scheduledTasks.firstIndex(where: { $0.taskID == dueTask.taskID }) else { return }
        if let nextRunDate = TrollScheduleParser.nextRunDate(for: scheduledTasks[currentIndex], afterRunAt: Date()) {
            scheduledTasks[currentIndex].lastRunDate = Date()
            scheduledTasks[currentIndex].nextRunDate = nextRunDate
        } else {
            scheduledTasks.remove(at: currentIndex)
        }
        persist()
    }

    private func persist() {
        guard TrollDailyMemory.isRecordingEnabled else { return }
        let jsonEncoder = JSONEncoder()
        jsonEncoder.dateEncodingStrategy = .iso8601
        jsonEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: trollSupportDirectoryURL, withIntermediateDirectories: true)
            try jsonEncoder.encode(scheduledTasks).write(to: Self.schedulesFileURL, options: .atomic)
        } catch {
            print("⚠️ Scheduler: could not save schedules (\(error.localizedDescription))")
        }
    }
}
