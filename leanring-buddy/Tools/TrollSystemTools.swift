//
//  TrollSystemTools.swift
//  leanring-buddy
//
//  Everyday "Jarvis" abilities for the agent:
//    - Calendar & Reminders (EventKit): today's/tomorrow's events, add an
//      event, add a reminder.
//    - Spoken timers: "remind me in 10 minutes to …" — Troll speaks when due.
//    - Media keys: play/pause, next, previous, volume up/down, mute,
//      brightness up/down (works with Spotify, Music, YouTube…).
//    - System status: battery, disk, memory, network.
//    - read_webpage: fetch a page as plain text (cheaper than screenshots).
//    - open_path: open a file/folder, optionally in a specific app.
//    - save_screenshot: save the screen to the Desktop.
//

import AppKit
import EventKit
import Foundation

// MARK: - Calendar & Reminders

@MainActor
enum TrollCalendarTools {
    private static let eventStore = EKEventStore()

    private static func requestAccess(to entityType: EKEntityType) async -> Bool {
        do {
            if entityType == .event {
                return try await eventStore.requestFullAccessToEvents()
            }
            return try await eventStore.requestFullAccessToReminders()
        } catch {
            print("⚠️ Calendar access failed: \(error.localizedDescription)")
            return false
        }
    }

    /// Events on a day ("today", "tomorrow", or YYYY-MM-DD).
    static func listEvents(dayDescription: String) async -> String {
        guard await requestAccess(to: .event) else {
            return "No calendar access. Allow Troll in System Settings → Privacy & Security → Calendars."
        }
        let normalizedDayDescription = dayDescription.lowercased()
        let requestedDay: Date
        if normalizedDayDescription == "tomorrow" || normalizedDayDescription == "besok" {
            requestedDay = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
        } else {
            requestedDay = TrollDailyMemory.date(fromDayDescription: dayDescription) ?? Date()
        }
        let dayStart = Calendar.current.startOfDay(for: requestedDay)
        let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        let dayPredicate = eventStore.predicateForEvents(withStart: dayStart, end: dayEnd, calendars: nil)
        let dayEvents = eventStore.events(matching: dayPredicate).sorted { $0.startDate < $1.startDate }
        guard !dayEvents.isEmpty else { return "No events on \(dayStart.formatted(date: .complete, time: .omitted))." }
        return dayEvents.map { dayEvent in
            let timeText = dayEvent.isAllDay ? "all day" : "\(dayEvent.startDate.formatted(date: .omitted, time: .shortened))–\(dayEvent.endDate.formatted(date: .omitted, time: .shortened))"
            let locationText = (dayEvent.location?.isEmpty == false) ? " @ \(dayEvent.location!)" : ""
            return "\(timeText): \(dayEvent.title ?? "(no title)")\(locationText)"
        }.joined(separator: "\n")
    }

    /// For break reminders: is a real meeting (other people or a call link)
    /// happening now, what comes next, and how many events start in the next
    /// 3 hours ("nothing else planned tonight"). Never asks for calendar
    /// access — without it the answers are empty (nil count = unknown).
    static func meetingStatus(now: Date = Date()) -> (isInMeetingNow: Bool, nextEventDescription: String?, upcomingEventCount: Int?) {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return (false, nil, nil) }
        let nearbyEventsPredicate = eventStore.predicateForEvents(
            withStart: now.addingTimeInterval(-12 * 60 * 60),
            end: now.addingTimeInterval(3 * 60 * 60),
            calendars: nil
        )
        let nearbyEvents = eventStore.events(matching: nearbyEventsPredicate).filter { !$0.isAllDay }
        let callLinkFragments = ["zoom.us", "meet.google", "teams.microsoft", "webex"]
        let isInMeetingNow = nearbyEvents.contains { nearbyEvent in
            guard nearbyEvent.startDate <= now, nearbyEvent.endDate > now else { return false }
            let eventText = [nearbyEvent.location, nearbyEvent.url?.absoluteString, nearbyEvent.notes]
                .compactMap { $0?.lowercased() }
                .joined(separator: " ")
            return nearbyEvent.hasAttendees || callLinkFragments.contains { eventText.contains($0) }
        }
        let nextEventDescription = nearbyEvents
            .filter { $0.startDate > now }
            .min { $0.startDate < $1.startDate }
            .map { nextEvent in
                let minutesUntilStart = Int(nextEvent.startDate.timeIntervalSince(now) / 60)
                return "\(nextEvent.title ?? "(no title)") at \(nextEvent.startDate.formatted(date: .omitted, time: .shortened)) (in \(minutesUntilStart) min)"
            }
        let upcomingEventCount = nearbyEvents.filter { $0.startDate > now }.count
        return (isInMeetingNow, nextEventDescription, upcomingEventCount)
    }

    /// `startText` like "2026-11-13 14:00".
    static func createEvent(title: String, startText: String, durationInMinutes: Int, location: String?) async -> String {
        guard await requestAccess(to: .event) else {
            return "No calendar access. Allow Troll in System Settings → Privacy & Security → Calendars."
        }
        guard let startDate = parseDateTime(startText) else {
            return "Error: start must look like YYYY-MM-DD HH:MM (got \"\(startText)\")."
        }
        let newEvent = EKEvent(eventStore: eventStore)
        newEvent.title = title
        newEvent.startDate = startDate
        newEvent.endDate = startDate.addingTimeInterval(TimeInterval(max(durationInMinutes, 5) * 60))
        newEvent.location = location
        newEvent.calendar = eventStore.defaultCalendarForNewEvents
        do {
            try eventStore.save(newEvent, span: .thisEvent)
            return "Added \"\(title)\" on \(startDate.formatted(date: .abbreviated, time: .shortened)) to \(newEvent.calendar?.title ?? "the calendar")."
        } catch {
            return "Error: could not save the event (\(error.localizedDescription))."
        }
    }

    static func createReminder(title: String, dueText: String?) async -> String {
        guard await requestAccess(to: .reminder) else {
            return "No reminders access. Allow Troll in System Settings → Privacy & Security → Reminders."
        }
        let newReminder = EKReminder(eventStore: eventStore)
        newReminder.title = title
        newReminder.calendar = eventStore.defaultCalendarForNewReminders()
        if let dueText, !dueText.isEmpty, let dueDate = parseDateTime(dueText) {
            newReminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: dueDate)
            newReminder.addAlarm(EKAlarm(absoluteDate: dueDate))
        }
        do {
            try eventStore.save(newReminder, commit: true)
            return "Added reminder \"\(title)\"\(newReminder.dueDateComponents == nil ? "" : " with an alert") in Reminders."
        } catch {
            return "Error: could not save the reminder (\(error.localizedDescription))."
        }
    }

    nonisolated static func parseDateTime(_ dateTimeText: String) -> Date? {
        let dateTimeFormatter = DateFormatter()
        dateTimeFormatter.locale = Locale(identifier: "en_US_POSIX")
        for dateTimeFormat in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
            dateTimeFormatter.dateFormat = dateTimeFormat
            if let parsedDate = dateTimeFormatter.date(from: dateTimeText.trimmingCharacters(in: .whitespaces)) {
                return parsedDate
            }
        }
        return nil
    }
}

// MARK: - Spoken Timers

/// In-app timers: when one fires, CompanionManager speaks its message.
@MainActor
final class TrollTimerCenter {
    static let shared = TrollTimerCenter()

    struct ScheduledTimer {
        let timerID: Int
        let message: String
        let fireDate: Date
        let task: Task<Void, Never>
    }

    /// Set by CompanionManager: speaks the message when a timer fires.
    var onTimerFired: ((String) -> Void)?
    private var scheduledTimers: [Int: ScheduledTimer] = [:]
    private var nextTimerID = 1

    func schedule(afterMinutes delayInMinutes: Double, message: String) -> String {
        let timerID = nextTimerID
        nextTimerID += 1
        let clampedDelayInSeconds = min(max(delayInMinutes * 60, 5), 24 * 3600)
        let fireDate = Date().addingTimeInterval(clampedDelayInSeconds)
        let timerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(clampedDelayInSeconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.scheduledTimers[timerID] = nil
            print("⏰ Timer \(timerID) fired: \(message)")
            self.onTimerFired?(message)
        }
        scheduledTimers[timerID] = ScheduledTimer(timerID: timerID, message: message, fireDate: fireDate, task: timerTask)
        return "Timer #\(timerID) set for \(fireDate.formatted(date: .omitted, time: .shortened)): \"\(message)\". (Timers live while Troll is running.)"
    }

    func listTimers() -> String {
        guard !scheduledTimers.isEmpty else { return "No timers running." }
        return scheduledTimers.values.sorted { $0.fireDate < $1.fireDate }.map {
            "#\($0.timerID) at \($0.fireDate.formatted(date: .omitted, time: .shortened)): \($0.message)"
        }.joined(separator: "\n")
    }

    func cancelTimer(timerID: Int) -> String {
        guard let scheduledTimer = scheduledTimers.removeValue(forKey: timerID) else { return "No timer #\(timerID)." }
        scheduledTimer.task.cancel()
        return "Cancelled timer #\(timerID)."
    }
}

// MARK: - Media Keys, System Status, Web, Files

@MainActor
enum TrollSystemTools {
    /// NX_KEYTYPE_* codes for the special keys on the Mac keyboard.
    static let mediaKeyCodeByAction: [String: Int32] = [
        "play_pause": 16, "next": 17, "previous": 18,
        "volume_up": 0, "volume_down": 1, "mute": 7,
        "brightness_up": 2, "brightness_down": 3
    ]

    /// Presses a media/special key like the physical keyboard does.
    static func pressMediaKey(action requestedAction: String, times: Int) -> String {
        guard let mediaKeyCode = mediaKeyCodeByAction[requestedAction] else {
            return "Unknown media action \"\(requestedAction)\". Use: \(mediaKeyCodeByAction.keys.sorted().joined(separator: ", "))."
        }
        let pressCount = min(max(times, 1), 16)
        for _ in 0..<pressCount {
            for isKeyDown in [true, false] {
                let keyStateFlag = isKeyDown ? 0xA : 0xB
                let mediaKeyEvent = NSEvent.otherEvent(
                    with: .systemDefined,
                    location: .zero,
                    modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(keyStateFlag << 8)),
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    subtype: 8, // NX_SUBTYPE_AUX_CONTROL_BUTTONS
                    data1: Int((mediaKeyCode << 16) | Int32(keyStateFlag << 8)),
                    data2: -1
                )
                if let mediaKeyCGEvent = mediaKeyEvent?.cgEvent {
                    ComputerActionExecutor.postSyntheticEvent(mediaKeyCGEvent)
                }
            }
            usleep(40_000)
        }
        return "Pressed \(requestedAction)\(pressCount > 1 ? " ×\(pressCount)" : "")."
    }

    static func systemStatus() async -> String {
        async let batteryOutput = TrollAgent.runShellCommand("pmset -g batt | tail -n +2", timeoutInSeconds: 10)
        async let diskOutput = TrollAgent.runShellCommand("df -h / | tail -1 | awk '{print $4\" free of \"$2}'", timeoutInSeconds: 10)
        async let memoryOutput = TrollAgent.runShellCommand("memory_pressure | tail -1; sysctl -n vm.swapusage", timeoutInSeconds: 10)
        // An HTTP check (ping is often blocked; the Wi-Fi name needs Location permission).
        async let networkOutput = TrollAgent.runShellCommand("echo \"interface $(route -n get default 2>/dev/null | awk '/interface/{print $2}')\"; code=$(curl -s -m 4 -o /dev/null -w '%{http_code}' https://www.apple.com/library/test/success.html); [ \"$code\" = 200 ] && echo internet: ok || echo \"internet: unreachable ($code)\"", timeoutInSeconds: 10)
        func cleanedOutput(_ shellOutput: String) -> String {
            shellOutput.components(separatedBy: "\n").dropFirst().joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return """
        Battery: \(cleanedOutput(await batteryOutput))
        Disk: \(cleanedOutput(await diskOutput))
        Memory: \(cleanedOutput(await memoryOutput))
        Network: \(cleanedOutput(await networkOutput))
        """
    }

    /// Downloads a page and returns readable text (scripts, styles and tags removed).
    static func readWebpage(urlText: String) async -> String {
        var normalizedURLText = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedURLText.contains("://") { normalizedURLText = "https://" + normalizedURLText }
        guard let pageURL = URL(string: normalizedURLText) else { return "Error: invalid URL." }
        var pageRequest = URLRequest(url: pageURL, timeoutInterval: 20)
        pageRequest.setValue("Mozilla/5.0 (Macintosh) Troll", forHTTPHeaderField: "User-Agent")
        do {
            let (pageData, pageResponse) = try await URLSession.shared.data(for: pageRequest)
            let statusCode = (pageResponse as? HTTPURLResponse)?.statusCode ?? 0
            let pageHTML = String(data: pageData, encoding: .utf8) ?? String(decoding: pageData, as: UTF8.self)
            let pageText = plainText(fromHTML: pageHTML)
            return "HTTP \(statusCode) — \(pageURL.absoluteString)\n" + String(pageText.prefix(10_000))
        } catch {
            return "Error: could not load the page (\(error.localizedDescription))."
        }
    }

    nonisolated static func plainText(fromHTML pageHTML: String) -> String {
        var pageText = pageHTML
        for blockPattern in [#"(?is)<script.*?</script>"#, #"(?is)<style.*?</style>"#, #"(?is)<noscript.*?</noscript>"#, #"(?s)<!--.*?-->"#] {
            pageText = pageText.replacingOccurrences(of: blockPattern, with: " ", options: .regularExpression)
        }
        pageText = pageText.replacingOccurrences(of: #"(?i)<(br|/p|/div|/li|/h[1-6]|/tr)[^>]*>"#, with: "\n", options: .regularExpression)
        pageText = pageText.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        let htmlEntities = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'"]
        for (htmlEntity, replacementCharacter) in htmlEntities {
            pageText = pageText.replacingOccurrences(of: htmlEntity, with: replacementCharacter)
        }
        pageText = pageText.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        pageText = pageText.replacingOccurrences(of: #"\n\s*\n+"#, with: "\n", options: .regularExpression)
        return pageText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Opens a file or folder, in a specific app when given (for example a
    /// project folder in "Visual Studio Code").
    static func openPath(_ rawPath: String, applicationName: String?) async -> String {
        let targetURL = TrollAgent.fileURL(fromPath: rawPath)
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            return "Error: \(targetURL.path) does not exist. Use find_files to locate it."
        }
        if let applicationName, !applicationName.isEmpty {
            guard let applicationURL = ComputerActionExecutor.findApplicationURL(named: applicationName) else {
                return "Error: app \"\(applicationName)\" not found."
            }
            let openConfiguration = NSWorkspace.OpenConfiguration()
            openConfiguration.activates = true
            do {
                try await NSWorkspace.shared.open([targetURL], withApplicationAt: applicationURL, configuration: openConfiguration)
                return "Opened \(targetURL.path) in \(applicationName)."
            } catch {
                return "Error: \(error.localizedDescription)"
            }
        }
        NSWorkspace.shared.open(targetURL)
        return "Opened \(targetURL.path)."
    }

    /// Saves a screenshot of all screens to the Desktop and returns the path.
    static func saveScreenshotToDesktop() async -> String {
        let timestamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: ".")
        // No spaces in the name: Hermes sends files to Telegram from a
        // "MEDIA:/path" line, and a space can cut the path short.
        let screenshotPath = "\(NSHomeDirectory())/Desktop/Troll-Screenshot-\(timestamp).png"
        let captureOutput = await TrollAgent.runShellCommand("screencapture -x '\(screenshotPath)'", timeoutInSeconds: 15)
        return FileManager.default.fileExists(atPath: screenshotPath)
            ? "Saved \(screenshotPath)."
            : "Error: screenshot failed (\(captureOutput.prefix(200)))."
    }

    /// Concurrently inspects running GUI apps, open windows across all Spaces/Stage Manager,
    /// active TCP listening servers/ports, top CPU processes, and Troll's own running tasks.
    static func listRunningActivity(filterQuery: String? = nil) async -> String {
        let trollTasksReport = TrollActiveTaskRegistry.shared.formattedSummary()
        let windowsAndAppsReport = TrollWindowManager.formattedWindowsAndAppsReport()

        async let topProcessesRaw = TrollAgent.runShellCommand("ps -axo pid=,pcpu=,%mem=,comm= -r | head -n 18", timeoutInSeconds: 8)
        async let listeningPortsRaw = TrollAgent.runShellCommand("lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR==1 || NR<=25 {print $1, $2, $9}'", timeoutInSeconds: 8)

        func bodyLines(_ shellOutput: String) -> [String] {
            shellOutput.components(separatedBy: .newlines)
                .dropFirst()
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }

        let processLines = filterActivityLines(bodyLines(await topProcessesRaw), query: filterQuery)
        let portLines = filterActivityLines(bodyLines(await listeningPortsRaw), query: filterQuery)
        let filteredWindowsAndApps = filterQuery?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? filterActivityLines(windowsAndAppsReport.components(separatedBy: .newlines), query: filterQuery).joined(separator: "\n")
            : windowsAndAppsReport

        var sections: [String] = []
        if !filteredWindowsAndApps.isEmpty {
            sections.append(filteredWindowsAndApps)
        }
        if !trollTasksReport.isEmpty {
            sections.append("Active Troll background tasks:\n" + trollTasksReport)
        }
        if !portLines.isEmpty {
            sections.append("Listening servers / ports:\n" + portLines.joined(separator: "\n"))
        }
        if !processLines.isEmpty {
            sections.append("Top active processes (PID %CPU %MEM COMMAND):\n" + processLines.joined(separator: "\n"))
        }
        return sections.isEmpty
            ? "Nothing matched \"\(filterQuery ?? "")\"."
            : sections.joined(separator: "\n\n")
    }

    nonisolated static func filterActivityLines(_ lines: [String], query: String?) -> [String] {
        guard let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return lines
        }
        return lines.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }
}

/// Shared tracker of live Troll background agent tasks so `get_task_status`, `cancel_task`,
/// and `list_running` always agree on what is currently executing.
@MainActor
final class TrollActiveTaskRegistry {
    static let shared = TrollActiveTaskRegistry()

    struct Entry {
        let callID: String
        let description: String
        let startedAt: Date
        var latestStatus: String
    }

    private(set) var entriesByCallID: [String: Entry] = [:]
    private(set) var insertionOrder: [String] = []

    func register(callID: String, description: String, initialStatus: String = "Starting...") {
        entriesByCallID[callID] = Entry(
            callID: callID,
            description: description,
            startedAt: Date(),
            latestStatus: initialStatus
        )
        insertionOrder.removeAll { $0 == callID }
        insertionOrder.append(callID)
    }

    func updateStatus(callID: String, statusText: String) {
        entriesByCallID[callID]?.latestStatus = statusText
    }

    func remove(callID: String) {
        entriesByCallID.removeValue(forKey: callID)
        insertionOrder.removeAll { $0 == callID }
    }

    func clearAll() {
        entriesByCallID.removeAll()
        insertionOrder.removeAll()
    }

    var latestActiveEntry: Entry? {
        guard let lastID = insertionOrder.last else { return nil }
        return entriesByCallID[lastID]
    }

    func formattedSummary(now: Date = Date()) -> String {
        let ordered = insertionOrder.compactMap { entriesByCallID[$0] }
        guard !ordered.isEmpty else { return "" }
        return ordered.enumerated().map { index, entry in
            let elapsed = max(0, Int(now.timeIntervalSince(entry.startedAt)))
            let step = entry.latestStatus.isEmpty ? "Working..." : entry.latestStatus
            return "\(index + 1). [\(elapsed)s] \"\(entry.description)\" — \(step)"
        }.joined(separator: "\n")
    }
}
