//
//  TrollCarePatterns.swift
//  leanring-buddy
//
//  Patterns that make Troll Care proactive without being a nuisance — WHEN
//  to speak and when to stay quiet. Taken from research and from shipping
//  assistants (sources in STATE.md, 2026-11-16):
//
//  - Deep focus and breakpoints (Iqbal & Bailey; ProAIDE field study):
//    a notification costs least at a task boundary, most in mid-task.
//  - Typing as a fatigue sign (office typing studies): speed drops and
//    corrections rise against the person's own habit.
//  - Meal time: no sensor can tell — one light question, learned from when
//    this user really leaves the desk for a meal-length break.
//  - Brow measure: confusion shows as lowered brows (AU4). Only RECORDED for
//    now, to see whether it can be read on this user's face at all.
//  - Daily recap (ChatGPT Pulse, Garmin Morning Report): one summary
//    instead of many interruptions.
//  - Honest back-off and good news (Duolingo, Garmin): say "I'll stop
//    reminding you", and say something kind after a real break.
//
//  Pure and unit-tested (leanring-buddyTests/TrollWellbeingTests.swift).
//  The rules that decide a reminder is DUE live in TrollWellbeingLogic.swift
//  (TrollWellbeingCoach); this file feeds it.
//

import CoreGraphics
import Foundation

// MARK: - Deep focus and breakpoints

/// "Deep focus" from what the Mac can see: the same app in front, the hands
/// busy, not a distraction window — for several minutes without a pause.
nonisolated struct TrollDeepFocusDetector: Equatable, Sendable {
    static let minutesInOneAppForDeepFocus: TimeInterval = 5
    /// A pause this long (or a missing sample: Mac asleep) ends the stretch.
    static let idleSecondsThatEndFocus: TimeInterval = 30

    private(set) var focusSince: Date?
    private var frontApplicationName: String?
    private var lastSampleDate: Date?

    /// Returns true while the user is in deep focus.
    /// `sameSessionApplicationNames`: apps the user goes back and forth
    /// between as one piece of work (TrollWindowSwitchingAnalyzer) — switching
    /// between them does not end the focus.
    mutating func update(date: Date, frontApplicationName newFrontApplicationName: String?, idleSeconds: TimeInterval, isDistractionInFront: Bool, sameSessionApplicationNames: Set<String> = []) -> Bool {
        let isSwitchInsideTheSession = sameSessionApplicationNames.count > 1
            && newFrontApplicationName.map(sameSessionApplicationNames.contains) == true
            && frontApplicationName.map(sameSessionApplicationNames.contains) == true
        let didApplicationChange = newFrontApplicationName != frontApplicationName && !isSwitchInsideTheSession
        let wasSamplingInterrupted = lastSampleDate.map { date.timeIntervalSince($0) > Self.idleSecondsThatEndFocus } ?? false
        frontApplicationName = newFrontApplicationName
        lastSampleDate = date

        let isWorkingNow = newFrontApplicationName != nil && !isDistractionInFront && idleSeconds < Self.idleSecondsThatEndFocus
        if !isWorkingNow || didApplicationChange || wasSamplingInterrupted {
            focusSince = isWorkingNow ? date : nil
        } else if focusSince == nil {
            focusSince = date
        }
        return focusMinutes(at: date) >= Int(Self.minutesInOneAppForDeepFocus)
    }

    func focusMinutes(at date: Date) -> Int {
        guard let focusSince else { return 0 }
        return max(0, Int(date.timeIntervalSince(focusSince) / 60))
    }
}

/// The moments a sentence costs least: the user just switched apps, paused,
/// or came back to the desk.
nonisolated enum TrollBreakpointDetector {
    static let pauseSecondsThatMakeABreakpoint: TimeInterval = 8
    /// A key pressed this recently means "in the middle of typing".
    static let typingNowSeconds: TimeInterval = 5

    static func isBreakpoint(didFrontApplicationChange: Bool, idleSeconds: TimeInterval, didUserJustComeBack: Bool) -> Bool {
        didFrontApplicationChange || didUserJustComeBack || idleSeconds >= pauseSecondsThatMakeABreakpoint
    }

    static func isTypingNow(secondsSinceKeyboardInput: TimeInterval) -> Bool {
        secondsSinceKeyboardInput < typingNowSeconds
    }
}

// MARK: - Typing as a fatigue sign

/// Counts only — how many keys and how many of them were Delete. Never
/// which keys. A sign = the last minutes are clearly slower AND need clearly
/// more corrections than this user's own habit.
nonisolated struct TrollTypingFatigueAnalyzer: Codable, Equatable, Sendable {
    struct ActiveMinute: Codable, Equatable, Sendable {
        let date: Date
        let keystrokes: Int
        let corrections: Int
    }

    /// Only minutes of real typing are compared (not a few shortcuts).
    static let keystrokesForAnActiveMinute = 40
    static let activeMinutesNeededForHabit = 30
    static let recentActiveMinutesNeeded = 8
    static let recentWindowMinutes: TimeInterval = 20
    static let slowShareOfUsualSpeed = 0.8
    static let correctionMultipleOfUsual = 1.5
    static let minimumRiseInCorrectionShare = 0.03
    static let minutesBetweenSigns: TimeInterval = 30
    /// About ten hours of typing — the habit follows the user over weeks.
    static let maximumActiveMinutesKept = 600

    private(set) var activeMinutes: [ActiveMinute] = []
    private var currentMinuteStartDate: Date?
    private var currentMinuteKeystrokes = 0
    private var currentMinuteCorrections = 0
    private var lastSignDate: Date?

    struct Comparison: Equatable, Sendable {
        let usualKeystrokesPerMinute: Double
        let recentKeystrokesPerMinute: Double
        let usualCorrectionShare: Double
        let recentCorrectionShare: Double

        var isSlowerAndLessAccurate: Bool {
            recentKeystrokesPerMinute <= usualKeystrokesPerMinute * TrollTypingFatigueAnalyzer.slowShareOfUsualSpeed
                && recentCorrectionShare >= max(
                    usualCorrectionShare * TrollTypingFatigueAnalyzer.correctionMultipleOfUsual,
                    usualCorrectionShare + TrollTypingFatigueAnalyzer.minimumRiseInCorrectionShare
                )
        }
    }

    /// Adds the keys counted since the last call. Returns true on the call
    /// where a typing-fatigue sign is newly seen (at most one per 30 min).
    mutating func record(keystrokes: Int, corrections: Int, at date: Date) -> Bool {
        if currentMinuteStartDate == nil { currentMinuteStartDate = date }
        currentMinuteKeystrokes += max(0, keystrokes)
        currentMinuteCorrections += max(0, corrections)
        guard let minuteStartDate = currentMinuteStartDate, date.timeIntervalSince(minuteStartDate) >= 60 else { return false }

        if currentMinuteKeystrokes >= Self.keystrokesForAnActiveMinute {
            activeMinutes.append(ActiveMinute(date: date, keystrokes: currentMinuteKeystrokes, corrections: currentMinuteCorrections))
            if activeMinutes.count > Self.maximumActiveMinutesKept {
                activeMinutes.removeFirst(activeMinutes.count - Self.maximumActiveMinutesKept)
            }
        }
        currentMinuteStartDate = date
        currentMinuteKeystrokes = 0
        currentMinuteCorrections = 0

        guard let comparison = comparison(at: date), comparison.isSlowerAndLessAccurate else { return false }
        if let lastSignDate, date.timeIntervalSince(lastSignDate) < Self.minutesBetweenSigns * 60 { return false }
        lastSignDate = date
        return true
    }

    /// The last 20 minutes against everything before them; nil until there
    /// is enough typing on both sides.
    func comparison(at date: Date) -> Comparison? {
        let recentStartDate = date.addingTimeInterval(-Self.recentWindowMinutes * 60)
        let recentMinutes = activeMinutes.filter { $0.date > recentStartDate }
        let habitMinutes = activeMinutes.filter { $0.date <= recentStartDate }
        guard recentMinutes.count >= Self.recentActiveMinutesNeeded,
              habitMinutes.count >= Self.activeMinutesNeededForHabit else { return nil }
        return Comparison(
            usualKeystrokesPerMinute: Self.medianKeystrokes(habitMinutes),
            recentKeystrokesPerMinute: Self.medianKeystrokes(recentMinutes),
            usualCorrectionShare: Self.correctionShare(habitMinutes),
            recentCorrectionShare: Self.correctionShare(recentMinutes)
        )
    }

    /// Recent share of Delete presses ÷ the usual share, for "stuck" (nil =
    /// not enough typing yet, or no corrections usually).
    func correctionRatio(at date: Date, recentMinutes: TimeInterval = 10) -> Double? {
        let recentStartDate = date.addingTimeInterval(-recentMinutes * 60)
        let recentActiveMinutes = activeMinutes.filter { $0.date > recentStartDate }
        let habitActiveMinutes = activeMinutes.filter { $0.date <= recentStartDate }
        guard recentActiveMinutes.count >= 3, habitActiveMinutes.count >= Self.activeMinutesNeededForHabit else { return nil }
        let usualShare = Self.correctionShare(habitActiveMinutes)
        guard usualShare > 0 else { return nil }
        return Self.correctionShare(recentActiveMinutes) / usualShare
    }

    private static func medianKeystrokes(_ minutes: [ActiveMinute]) -> Double {
        let sortedKeystrokes = minutes.map(\.keystrokes).sorted()
        return Double(sortedKeystrokes[sortedKeystrokes.count / 2])
    }

    private static func correctionShare(_ minutes: [ActiveMinute]) -> Double {
        let totalKeystrokes = minutes.reduce(0) { $0 + $1.keystrokes }
        guard totalKeystrokes > 0 else { return 0 }
        return Double(minutes.reduce(0) { $0 + $1.corrections }) / Double(totalKeystrokes)
    }
}

// MARK: - Meal time

nonisolated enum TrollMeal: String, CaseIterable, Codable, Sendable {
    case lunch
    case dinner

    /// Used until Troll has seen when this user really eats.
    var defaultMinuteOfDay: Int {
        switch self {
        case .lunch: return 12 * 60 + 30
        case .dinner: return 19 * 60
        }
    }

    func name(replyInIndonesian: Bool) -> String {
        switch self {
        case .lunch: return replyInIndonesian ? "makan siang" : "lunch"
        case .dinner: return replyInIndonesian ? "makan malam" : "dinner"
        }
    }
}

/// No sensor can see whether the user has eaten. So: Troll learns the usual
/// time from when the user really leaves the desk for a meal-length break,
/// and asks once — only when they are still sitting well past that time.
nonisolated struct TrollMealTracker: Codable, Equatable, Sendable {
    static let minutesOfBreakThatCountAsAMeal = 15
    static let minutesAroundTheDefaultTimeThatBelongToAMeal = 120
    static let mealBreaksNeededToLearn = 3
    static let daysRemembered = 14
    static let minutesAfterUsualTimeBeforeAsking = 30
    static let minutesAfterUsualTimeToStopAsking = 150
    /// A long break this early before the usual time already was the meal.
    static let minutesBeforeUsualTimeABreakStillCounts = 90
    static let minimumSittingMinutesBeforeAsking = 30

    private(set) var mealBreakStartDates: [Date] = []
    private(set) var lastLongBreakEndDate: Date?
    private(set) var askedKeys: [String] = []

    private static func minuteOfDay(_ date: Date, calendar: Calendar) -> Int {
        let timeComponents = calendar.dateComponents([.hour, .minute], from: date)
        return (timeComponents.hour ?? 0) * 60 + (timeComponents.minute ?? 0)
    }

    static func meal(forBreakStartingAt date: Date, calendar: Calendar) -> TrollMeal? {
        let startMinuteOfDay = minuteOfDay(date, calendar: calendar)
        return TrollMeal.allCases.first { abs(startMinuteOfDay - $0.defaultMinuteOfDay) <= minutesAroundTheDefaultTimeThatBelongToAMeal }
    }

    /// Every break that ended: a long one near a meal time teaches the habit.
    mutating func recordBreak(startDate: Date, minutes: Int, calendar: Calendar = .current) {
        guard minutes >= Self.minutesOfBreakThatCountAsAMeal else { return }
        lastLongBreakEndDate = startDate.addingTimeInterval(Double(minutes) * 60)
        if Self.meal(forBreakStartingAt: startDate, calendar: calendar) != nil {
            mealBreakStartDates.append(startDate)
        }
        let oldestKeptDate = startDate.addingTimeInterval(-Double(Self.daysRemembered) * 24 * 60 * 60)
        mealBreakStartDates.removeAll { $0 < oldestKeptDate }
    }

    /// The median of this user's own meal breaks (at least three), else the default.
    func usualMinuteOfDay(for meal: TrollMeal, now: Date, calendar: Calendar = .current) -> Int {
        let oldestCountedDate = now.addingTimeInterval(-Double(Self.daysRemembered) * 24 * 60 * 60)
        let startMinutes = mealBreakStartDates
            .filter { $0 >= oldestCountedDate && Self.meal(forBreakStartingAt: $0, calendar: calendar) == meal }
            .map { Self.minuteOfDay($0, calendar: calendar) }
            .sorted()
        guard startMinutes.count >= Self.mealBreaksNeededToLearn else { return meal.defaultMinuteOfDay }
        return startMinutes[startMinutes.count / 2]
    }

    private static func askedKey(_ meal: TrollMeal, on date: Date, calendar: Calendar) -> String {
        "\(TrollCareScenarioTally.dayKey(for: date, calendar: calendar))-\(meal.rawValue)"
    }

    /// The meal to ask about now, if any: well past the usual time, still at
    /// the desk, no long break since, and not asked yet today.
    func dueMeal(now: Date, sittingMinutes: Int, calendar: Calendar = .current) -> TrollMeal? {
        guard sittingMinutes >= Self.minimumSittingMinutesBeforeAsking else { return nil }
        let nowMinuteOfDay = Self.minuteOfDay(now, calendar: calendar)
        for meal in TrollMeal.allCases {
            let usualMinute = usualMinuteOfDay(for: meal, now: now, calendar: calendar)
            guard nowMinuteOfDay >= usualMinute + Self.minutesAfterUsualTimeBeforeAsking,
                  nowMinuteOfDay <= usualMinute + Self.minutesAfterUsualTimeToStopAsking,
                  !askedKeys.contains(Self.askedKey(meal, on: now, calendar: calendar)) else { continue }
            let earliestBreakThatCounts = now.addingTimeInterval(-Double(nowMinuteOfDay - usualMinute + Self.minutesBeforeUsualTimeABreakStillCounts) * 60)
            if let lastLongBreakEndDate, lastLongBreakEndDate >= earliestBreakThatCounts { continue }
            return meal
        }
        return nil
    }

    /// The microphone heard chewing near a meal time: the meal happened at the
    /// desk. Counts like a meal break (no "have you eaten?") and teaches the
    /// time. Returns the meal on the first time it is recorded that day.
    @discardableResult
    mutating func recordMealEatenAtTheDesk(at date: Date, calendar: Calendar = .current) -> TrollMeal? {
        guard let eatenMeal = Self.meal(forBreakStartingAt: date, calendar: calendar) else { return nil }
        let todayKey = TrollCareScenarioTally.dayKey(for: date, calendar: calendar)
        let isAlreadyRecordedToday = mealBreakStartDates.contains {
            TrollCareScenarioTally.dayKey(for: $0, calendar: calendar) == todayKey && Self.meal(forBreakStartingAt: $0, calendar: calendar) == eatenMeal
        }
        lastLongBreakEndDate = date
        guard !isAlreadyRecordedToday else { return nil }
        mealBreakStartDates.append(date)
        return eatenMeal
    }

    /// The user said a break was not a meal: it no longer teaches the meal time.
    mutating func forgetMealBreak(startingNear startDate: Date) {
        mealBreakStartDates.removeAll { abs($0.timeIntervalSince(startDate)) < 120 }
    }

    mutating func markAsked(_ meal: TrollMeal, at date: Date, calendar: Calendar = .current) {
        askedKeys.append(Self.askedKey(meal, on: date, calendar: calendar))
        if askedKeys.count > 30 { askedKeys.removeFirst(askedKeys.count - 30) }
    }
}

// MARK: - Brow measure (recorded only)

/// Lowered brows are the most consistent facial sign of confusion in the
/// research. Whether Apple Vision's landmarks show it on THIS user's face is
/// unknown — so the number is only written to the dataset for now.
nonisolated enum TrollBrowMeasure {
    /// Distance from eyebrow to eye ÷ eye width, mean of both sides.
    /// Smaller = brows lowered. nil when a side is missing.
    static func browEyeGap(leftEyebrowPoints: [CGPoint], leftEyePoints: [CGPoint], rightEyebrowPoints: [CGPoint], rightEyePoints: [CGPoint]) -> Double? {
        func gap(eyebrowPoints: [CGPoint], eyePoints: [CGPoint]) -> Double? {
            guard !eyebrowPoints.isEmpty, eyePoints.count >= 2,
                  let eyeLeftmostX = eyePoints.map(\.x).min(), let eyeRightmostX = eyePoints.map(\.x).max(),
                  eyeRightmostX > eyeLeftmostX else { return nil }
            let eyebrowMeanY = eyebrowPoints.map(\.y).reduce(0, +) / CGFloat(eyebrowPoints.count)
            let eyeMeanY = eyePoints.map(\.y).reduce(0, +) / CGFloat(eyePoints.count)
            return Double(abs(eyebrowMeanY - eyeMeanY) / (eyeRightmostX - eyeLeftmostX))
        }
        guard let leftGap = gap(eyebrowPoints: leftEyebrowPoints, eyePoints: leftEyePoints),
              let rightGap = gap(eyebrowPoints: rightEyebrowPoints, eyePoints: rightEyePoints) else { return nil }
        return (leftGap + rightGap) / 2
    }
}

// MARK: - Daily recap

/// Yesterday in a few facts, read from the tagged care log.
nonisolated enum TrollCareDailyRecap {
    struct Counts: Equatable, Sendable {
        var breaks = 0
        var breakMinutes = 0
        var longEyeClosures = 0
        var timesFellAsleep = 0
        var yawns = 0
        var phoneEpisodes = 0
        var typingFatigueSigns = 0
        var questions = 0
        var yesAnswers = 0
        var silentNotices = 0
        var noticesHeeded = 0
        var spokenReminders = 0
        /// The body and the phone (camera body pose and built-in classifier).
        var stretches = 0
        var standUps = 0
        var phoneSightings = 0
        /// Recorded only — uncertain (TrollZoneOutDetector).
        var zonedOutEpisodes = 0
        var zonedOutSeconds = 0

        var isEmpty: Bool { self == Counts() }
    }

    /// The tag and the key=value numbers of one care-log line.
    static func parse(logLine: String) -> (tag: String, values: [String: String])? {
        guard let tagStart = logLine.range(of: "[care:"), let tagEnd = logLine.range(of: "]", range: tagStart.upperBound..<logLine.endIndex) else { return nil }
        let tag = String(logLine[tagStart.upperBound..<tagEnd.lowerBound])
        var values: [String: String] = [:]
        if let valuesStart = logLine.range(of: " | ", options: .backwards) {
            for valuePair in logLine[valuesStart.upperBound...].split(separator: " ") {
                let pairParts = valuePair.split(separator: "=", maxSplits: 1)
                if pairParts.count == 2 { values[String(pairParts[0])] = String(pairParts[1]) }
            }
        }
        return (tag, values)
    }

    static func counts(fromLogLines logLines: [String]) -> Counts {
        var counts = Counts()
        for logLine in logLines {
            guard let parsedLine = parse(logLine: logLine) else { continue }
            switch parsedLine.tag {
            case TrollCareLogTag.breakEnded.rawValue:
                counts.breaks += 1
                counts.breakMinutes += Int(parsedLine.values["minutes"] ?? "") ?? 0
            case TrollCareLogTag.eyesClosed.rawValue:
                if parsedLine.values["level"] == "drowsy" { counts.longEyeClosures += 1 } else { counts.timesFellAsleep += 1 }
            case TrollCareLogTag.yawn.rawValue: counts.yawns += 1
            case TrollCareLogTag.headDown.rawValue: counts.phoneEpisodes += 1
            case TrollCareLogTag.typingFatigue.rawValue: counts.typingFatigueSigns += 1
            case TrollCareLogTag.asked.rawValue: counts.questions += 1
            case TrollCareLogTag.answered.rawValue:
                if parsedLine.values["answer"] == "yes" { counts.yesAnswers += 1 }
            case TrollCareLogTag.noticeShown.rawValue: counts.silentNotices += 1
            case TrollCareLogTag.heeded.rawValue: counts.noticesHeeded += 1
            case TrollCareLogTag.said.rawValue:
                // Gentle sentences only — greetings are not reminders.
                if let scenarioName = parsedLine.values["scenario"], scenarioName != TrollCareScenario.welcomeBack.rawValue {
                    counts.spokenReminders += 1
                }
            case TrollCareLogTag.stretched.rawValue: counts.stretches += 1
            case TrollCareLogTag.stoodUp.rawValue: counts.standUps += 1
            case TrollCareLogTag.phoneSeen.rawValue: counts.phoneSightings += 1
            case TrollCareLogTag.zonedOut.rawValue:
                counts.zonedOutEpisodes += 1
                counts.zonedOutSeconds += Int(Double(parsedLine.values["seconds"] ?? "") ?? 0)
            default:
                break // rehearsals, settings, camera on/off… are not part of the day's story
            }
        }
        return counts
    }

    /// Facts for the morning briefing (the briefing model words them), or
    /// nil when there is nothing to tell.
    static func text(counts: Counts, deskMinutes: Int?) -> String? {
        guard !counts.isEmpty || (deskMinutes ?? 0) > 0 else { return nil }
        var recapParts: [String] = []
        if let deskMinutes, deskMinutes > 0 {
            let deskText = deskMinutes >= 60 ? "\(deskMinutes / 60) h \(deskMinutes % 60) min" : "\(deskMinutes) min"
            recapParts.append("about \(deskText) at the desk")
        }
        recapParts.append(counts.breaks == 0 ? "no real break" : "\(counts.breaks) break\(counts.breaks == 1 ? "" : "s") (\(counts.breakMinutes) min in total)")
        if counts.longEyeClosures > 0 { recapParts.append("eyes closed for more than 3 s \(counts.longEyeClosures) time\(counts.longEyeClosures == 1 ? "" : "s")") }
        if counts.timesFellAsleep > 0 { recapParts.append("fell asleep at the desk \(counts.timesFellAsleep) time\(counts.timesFellAsleep == 1 ? "" : "s")") }
        if counts.yawns > 0 { recapParts.append("\(counts.yawns) yawn\(counts.yawns == 1 ? "" : "s")") }
        if counts.typingFatigueSigns > 0 { recapParts.append("typing slowed down \(counts.typingFatigueSigns) time\(counts.typingFatigueSigns == 1 ? "" : "s")") }
        if counts.phoneEpisodes > 0 { recapParts.append("looked down at the phone \(counts.phoneEpisodes) time\(counts.phoneEpisodes == 1 ? "" : "s")") }
        if counts.stretches > 0 { recapParts.append("stretched \(counts.stretches) time\(counts.stretches == 1 ? "" : "s")") }
        if counts.standUps > 0 { recapParts.append("stood up \(counts.standUps) time\(counts.standUps == 1 ? "" : "s")") }
        if counts.questions > 0 { recapParts.append("Troll asked \(counts.questions) question\(counts.questions == 1 ? "" : "s") (\(counts.yesAnswers) answered yes)") }
        if counts.silentNotices > 0 {
            recapParts.append("\(counts.silentNotices) silent reminder\(counts.silentNotices == 1 ? "" : "s"), \(counts.noticesHeeded) followed without a word, \(counts.spokenReminders) had to be said out loud")
        }
        return "Troll Care yesterday: " + recapParts.joined(separator: "; ") + "."
    }
}

// MARK: - The days so far

/// The days behind the Analysis page's grid, from the dataset (numbers only,
/// calendar days like the care-log files). Time at the Mac = the "periodic"
/// rows, one per 5 minutes at the desk. Signs are counted once per event: a
/// closure that grows to 15 s, and its end, are follow-up rows of the same
/// closure.
nonisolated enum TrollCareDayHistory {
    struct Day: Equatable, Sendable {
        let dayStart: Date
        var deskMinutes = 0
        var longEyeClosures = 0
        var yawns = 0
        var headDownEpisodes = 0
        var typingSlowdowns = 0
    }

    static func days(fromDatasetRows datasetRows: [TrollCareDatasetRow], calendar: Calendar = .current) -> [Day] {
        let minutesPerPeriodicRow = Int(TrollCareDataset.secondsBetweenPeriodicRows / 60)
        var daysByStart: [Date: Day] = [:]
        for datasetRow in datasetRows {
            let dayStart = calendar.startOfDay(for: datasetRow.date)
            var day = daysByStart[dayStart] ?? Day(dayStart: dayStart)
            switch (datasetRow.rowKind, datasetRow.signKind) {
            case ("periodic", _): day.deskMinutes += minutesPerPeriodicRow
            case ("sign", "eyesClosed3s"): day.longEyeClosures += 1
            case ("sign", "yawn"): day.yawns += 1
            case ("sign", "headDown"): day.headDownEpisodes += 1
            case ("sign", "typingFatigue"): day.typingSlowdowns += 1
            default: continue // answers, feedback, and follow-ups of a closure
            }
            daysByStart[dayStart] = day
        }
        return daysByStart.values.sorted { $0.dayStart < $1.dayStart }
    }

    /// How dark a day's square is: 0 = nothing recorded, then under 1 h,
    /// 1–3 h, 3–6 h, 6 h or more at the Mac.
    static func level(deskMinutes: Int) -> Int {
        if deskMinutes <= 0 { return 0 }
        if deskMinutes < 60 { return 1 }
        if deskMinutes < 180 { return 2 }
        if deskMinutes < 360 { return 3 }
        return 4
    }

    /// "1 h 20 min", "2 h", "45 min".
    static func durationText(minutes: Int) -> String {
        guard minutes >= 60 else { return "\(max(0, minutes)) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// The facts of one day for its square's tooltip; zeros are left out.
    static func factsText(for day: Day) -> String {
        var factParts = [day.deskMinutes > 0 ? "\(durationText(minutes: day.deskMinutes)) at the Mac" : "no time at the Mac recorded"]
        func addCount(_ count: Int, _ singular: String, _ plural: String) {
            if count > 0 { factParts.append("\(count) \(count == 1 ? singular : plural)") }
        }
        addCount(day.longEyeClosures, "eye closure over 3 s", "eye closures over 3 s")
        addCount(day.yawns, "yawn", "yawns")
        addCount(day.headDownEpisodes, "time head down", "times head down")
        addCount(day.typingSlowdowns, "typing slowdown", "typing slowdowns")
        return factParts.joined(separator: " · ")
    }
}

// MARK: - Honest back-off and good news

nonisolated enum TrollCareEncouragement {
    static let minutesOfBreakWorthPraising = 3
    static let minutesBetweenPraise: TimeInterval = 90

    /// "Sometimes" = after a real break, at most once in 90 minutes.
    static func shouldPraiseBreak(awaySeconds: Int, lastPraiseDate: Date?, now: Date) -> Bool {
        guard awaySeconds >= minutesOfBreakWorthPraising * 60 else { return false }
        guard let lastPraiseDate else { return true }
        return now.timeIntervalSince(lastPraiseDate) >= minutesBetweenPraise * 60
    }

    static func breakPraiseSentence(awayMinutes: Int, replyInIndonesian: Bool) -> String {
        replyInIndonesian
            ? "Bagus, Pak — istirahat sungguhan \(awayMinutes) menit."
            : "Good, sir — a real \(awayMinutes)-minute break."
    }

    /// Said once, when the third "later" in a row makes Troll go quiet.
    static func goingQuietSentence(replyInIndonesian: Bool) -> String {
        replyInIndonesian
            ? "Baik Pak, saya berhenti mengingatkan soal istirahat dulu, sampai Anda benar-benar istirahat."
            : "Alright sir, I'll stop reminding you about breaks until you've really taken one."
    }

    static func goingQuietPillNotice(replyInIndonesian: Bool) -> String {
        replyInIndonesian ? "Pengingat istirahat berhenti dulu" : "Break reminders paused for now"
    }
}

// MARK: - What the voice model is told (care mode)

/// Troll has two jobs in one voice. ACTION mode: the user asks, Troll does
/// (open, search, answer). CARE mode: Troll's sensors noticed something and
/// Troll speaks first. Everything Troll Care wants said reaches the realtime
/// voice model as ONE marked message with three parts — what to say, why
/// (the facts behind it), and what to do next — so the model's words and
/// Troll's log are about the same thing.
///
/// Why the facts: on 2026-11-16 the user answered a care question with
/// "Why?" and the voice model had nothing to say — it had only been given
/// the sentence.
nonisolated struct TrollCareMessage: Equatable, Sendable {
    enum Kind: String, Sendable {
        /// A yes/no question: wait for the answer and report it.
        case ask = "ASK"
        /// One sentence, no answer needed.
        case say = "SAY"
        /// Urgent (fell asleep): said at once, then a yes/no answer.
        case warn = "WARN"
    }

    let kind: Kind
    let sentence: String
    /// What the sensors measured — the only reasons the model may give.
    var facts: String? = nil

    var expectsAnswer: Bool { kind != .say }

    private var whyLine: String {
        guard let facts, !facts.isEmpty else {
            return "If the user asks why, say you noticed it through Troll's sensors and offer to open Troll Care — do not invent a reason."
        }
        return "Why (the only facts you may give if the user asks why — never invent others): \(facts)"
    }

    private var afterwardsLine: String {
        switch kind {
        case .ask, .warn:
            return "Then wait for the user's clear yes or no to THIS question and call answer_permission with it. Anything they said before you asked is not the answer."
        case .say:
            return "No answer is needed: do not add a question, and stay quiet unless the user replies."
        }
    }

    /// Sent into a conversation that is already open.
    var directiveText: String {
        let howToSayIt = kind == .warn ? "Say this at once, clearly" : "Say this now, warmly and briefly"
        return """
        [TROLL CARE · \(kind.rawValue)] From Troll's own sensors — the user did not say this.
        \(howToSayIt): "\(sentence)"
        \(whyLine)
        \(afterwardsLine)
        """
    }

    /// Added to the system instruction of a session Troll Care opens itself
    /// (the user did not call Troll, so there is no greeting).
    var sessionOpeningSection: String {
        """


        THIS SESSION WAS OPENED BY TROLL CARE (your wellbeing sensors), NOT BY THE USER. The user has not said anything and did not call you. \
        Do not greet them and do not ask what you can do. When you receive the start signal, your first turn is to say this to the user, word for word, warmly: \
        "\(sentence)"
        \(whyLine)
        \(afterwardsLine)
        """
    }

    /// The facts behind a gentle sentence.
    static func facts(for careNudge: TrollCareNudge, settings: TrollWellbeingSettings) -> String {
        let waitedMinutes = Int(settings.secondsAfterSilentNoticeBeforeSpeaking / 60)
        switch careNudge {
        case .eyeRest:
            return "The user's face has been towards the screen for \(settings.eyeRestMinutes) minutes without a \(Int(settings.lookAwaySecondsThatRestTheEyes))-second look away, and a silent notice in the pill \(waitedMinutes) minutes ago changed nothing."
        case .tooCloseToScreen:
            return "The camera estimates the user has been closer than about \(Int(TrollWellbeingAssessment.tooCloseCentimeters)) cm to the screen for over \(Int(settings.tooCloseSecondsBeforeNudge / 60)) minutes (an estimate from the size of the face, about ±25 %), and a silent notice \(waitedMinutes) minutes ago changed nothing."
        case .dimLight:
            return "The camera picture has been dark for \(settings.dimLightMinutesBeforeNudge) minutes, and a silent notice \(waitedMinutes) minutes ago changed nothing."
        case .coughing:
            return "The microphone (sound types only, nothing recorded) heard at least \(settings.coughsBeforeWaterNudge) coughs or sneezes in the last 30 minutes, and a silent notice \(waitedMinutes) minutes ago changed nothing. Do not guess an illness."
        }
    }
}

// MARK: - One status that changes

/// What Troll currently understands the user to be doing — one word that
/// changes as the day goes: shown in the Troll Care window, written to the
/// log when it changes, and told to the voice model.
nonisolated enum TrollCareState: String, CaseIterable, Sendable {
    case notWatching
    case napping
    case onBreak
    case away
    case talking
    case tired
    case stuck
    case distracted
    case deepFocus
    case working
    case reading
    case offScreen
    case idle

    var title: String {
        switch self {
        case .notWatching: return "Not watching"
        case .napping: return "Napping"
        case .onBreak: return "On a break"
        case .away: return "Away"
        case .talking: return "With someone"
        case .tired: return "Tired signs"
        case .stuck: return "Stuck"
        case .distracted: return "Distracted"
        case .deepFocus: return "Deep focus"
        case .working: return "Working"
        case .reading: return "Reading / watching"
        case .offScreen: return "Off the screen"
        case .idle: return "Idle"
        }
    }

    var systemIconName: String {
        switch self {
        case .notWatching: return "eye.slash"
        case .napping: return "bed.double.fill"
        case .onBreak: return "cup.and.saucer.fill"
        case .away: return "figure.walk"
        case .talking: return "bubble.left.and.bubble.right"
        case .tired: return "battery.25percent"
        case .stuck: return "lifepreserver"
        case .distracted: return "play.rectangle"
        case .deepFocus: return "scope"
        case .working: return "keyboard"
        case .reading: return "book"
        case .offScreen: return "hand.raised"
        case .idle: return "pause.circle"
        }
    }

    static let tiredSignsForTheTiredState = 2
    static let idleSecondsBeforeIdle: TimeInterval = 60

    /// The most important thing that is true wins.
    static func derive(
        isWatching: Bool,
        isNapping: Bool,
        isOnBreak: Bool,
        hasSteppedAway: Bool,
        tiredSignCount: Int,
        isDistractionInFront: Bool,
        isInDeepFocus: Bool,
        idleSeconds: TimeInterval,
        isConversationInTheRoom: Bool = false,
        isStuck: Bool = false,
        isFaceTowardScreen: Bool? = nil
    ) -> TrollCareState {
        if !isWatching { return .notWatching }
        if isNapping { return .napping }
        if isOnBreak { return .onBreak }
        if hasSteppedAway { return .away }
        if isConversationInTheRoom { return .talking }
        if tiredSignCount >= tiredSignsForTheTiredState { return .tired }
        if isStuck { return .stuck }
        if isDistractionInFront { return .distracted }
        if isInDeepFocus { return .deepFocus }
        if idleSeconds < idleSecondsBeforeIdle { return .working }
        // Hands still: the camera tells reading/watching from looking elsewhere.
        if let isFaceTowardScreen { return isFaceTowardScreen ? .reading : .offScreen }
        return .idle
    }
}

/// A new state only counts once it has lasted a little, so the status does
/// not flicker between "working" and "idle" with every pause.
nonisolated struct TrollCareStateTracker: Equatable, Sendable {
    static let secondsAStateMustLast: TimeInterval = 10

    private(set) var state: TrollCareState = .notWatching
    private(set) var stateSince: Date?
    private var candidateState: TrollCareState?
    private var candidateSince: Date?

    /// Returns the change (from → to) on the call where it becomes official.
    mutating func update(_ observedState: TrollCareState, at date: Date) -> (from: TrollCareState, to: TrollCareState)? {
        guard observedState != state else {
            candidateState = nil
            candidateSince = nil
            return nil
        }
        if candidateState != observedState {
            candidateState = observedState
            candidateSince = date
        }
        guard let candidateSince, date.timeIntervalSince(candidateSince) >= Self.secondsAStateMustLast else { return nil }
        let previousState = state
        state = observedState
        stateSince = candidateSince
        candidateState = nil
        self.candidateSince = nil
        return (previousState, observedState)
    }

    func minutesInState(at date: Date) -> Int {
        guard let stateSince else { return 0 }
        return max(0, Int(date.timeIntervalSince(stateSince) / 60))
    }
}

// MARK: - Key points for the side bar

/// One ring of the side bar at the screen edge: only what matters right now.
nonisolated struct TrollKeyPoint: Equatable, Sendable, Identifiable {
    enum Kind: String, Sendable {
        case focus
        case breakTimer
        case eyeRest
    }

    let kind: Kind
    /// 0…1 — how full the ring is.
    let progress: Double
    /// The few characters under the ring ("78", "12m", "now").
    let label: String
    let level: TrollCareLevel
    let title: String
    /// Shown in the small card next to the ring.
    let detailLines: [String]

    var id: String { kind.rawValue }

    var systemIconName: String {
        switch kind {
        case .focus: return "scope"
        case .breakTimer: return "cup.and.saucer"
        case .eyeRest: return "eye"
        }
    }

    /// One word under a ring.
    var shortName: String {
        switch kind {
        case .focus: return "Focus"
        case .breakTimer: return "Break"
        case .eyeRest: return "Eye rest"
        }
    }
}

/// The side bar stands in for the Troll Care window: it shows while that
/// window is hidden (closed or minimised) and steps aside while it is open
/// — the same numbers would be on screen twice.
nonisolated enum TrollEdgeBarVisibility {
    static func isVisible(isTrollCareOn: Bool, isSideBarSwitchedOn: Bool, isScreenLocked: Bool, isTrollCareWindowInView: Bool) -> Bool {
        isTrollCareOn && isSideBarSwitchedOn && !isScreenLocked && !isTrollCareWindowInView
    }
}

nonisolated enum TrollKeyPoints {
    /// A ring turns to "soon" this many minutes before its moment.
    static let minutesThatCountAsSoon = 3

    static func focus(combinedScore: Int, cameraScore: Int?, keyboardScore: Int, mouseScore: Int, windowScore: Int, careStateTitle: String) -> TrollKeyPoint {
        let level: TrollCareLevel = combinedScore >= 70 ? .good : (combinedScore >= 40 ? .warning : .critical)
        return TrollKeyPoint(
            kind: .focus,
            progress: Double(max(0, min(100, combinedScore))) / 100,
            label: "\(combinedScore)",
            level: level,
            title: "Focus \(combinedScore)",
            detailLines: [
                "Right now: \(careStateTitle)",
                "Eyes \(cameraScore.map { "\($0)" } ?? "—") · Keyboard \(keyboardScore) · Mouse \(mouseScore) · Window \(windowScore)"
            ]
        )
    }

    /// `nextBreakReminderDate` nil = no question is coming (on a break, paused, or quiet after three "later"s).
    static func breakTimer(sittingSeconds: TimeInterval, sittingLimitMinutes: Int, nextBreakReminderDate: Date?, isPaused: Bool, now: Date) -> TrollKeyPoint {
        let sittingMinutes = Int(sittingSeconds / 60)
        let deskLine = "At the desk \(sittingMinutes) min · break every \(sittingLimitMinutes) min"
        if isPaused {
            return TrollKeyPoint(kind: .breakTimer, progress: 0, label: "paused", level: .unknown, title: "Break reminder paused", detailLines: [deskLine])
        }
        guard let nextBreakReminderDate else {
            return TrollKeyPoint(kind: .breakTimer, progress: 0, label: "—", level: .unknown, title: "No break question coming", detailLines: [deskLine])
        }
        let secondsLeft = nextBreakReminderDate.timeIntervalSince(now)
        let limitSeconds = Double(max(1, sittingLimitMinutes)) * 60
        let progress = max(0, min(1, 1 - secondsLeft / limitSeconds))
        guard secondsLeft > 0 else {
            return TrollKeyPoint(kind: .breakTimer, progress: 1, label: "now", level: .warning, title: "Time for a break", detailLines: [deskLine])
        }
        let minutesLeft = Int((secondsLeft / 60).rounded(.up))
        return TrollKeyPoint(
            kind: .breakTimer,
            progress: progress,
            label: "\(minutesLeft)m",
            level: minutesLeft <= minutesThatCountAsSoon ? .warning : .good,
            title: "Break in \(minutesLeft) min",
            detailLines: [deskLine]
        )
    }

    /// `isWatching` false = the camera is off or the eye-rest scenario is switched off.
    static func eyeRest(screenGazeMinutes: Int, eyeRestMinutes: Int, isWatching: Bool) -> TrollKeyPoint {
        guard isWatching else {
            return TrollKeyPoint(kind: .eyeRest, progress: 0, label: "—", level: .unknown, title: "Eye rest is not watched", detailLines: ["Needs the camera and the Eye rest scenario."])
        }
        let minutesLeft = eyeRestMinutes - screenGazeMinutes
        let gazeLine = "Eyes on the screen \(screenGazeMinutes) of \(eyeRestMinutes) min"
        guard minutesLeft > 0 else {
            return TrollKeyPoint(kind: .eyeRest, progress: 1, label: "now", level: .warning, title: "Look far away for 20 seconds", detailLines: [gazeLine])
        }
        return TrollKeyPoint(
            kind: .eyeRest,
            progress: max(0, min(1, Double(screenGazeMinutes) / Double(max(1, eyeRestMinutes)))),
            label: "\(minutesLeft)m",
            level: minutesLeft <= minutesThatCountAsSoon ? .warning : .good,
            title: "Eye rest in \(minutesLeft) min",
            detailLines: [gazeLine, "A 20-second look away starts the count again."]
        )
    }
}

// MARK: - One way of caring, whatever the brain

/// The care principles every brain gets — Gemini realtime, the Claude /
/// Hermes agent and the local model — so Troll thinks and asks the same way
/// in every mode (the user asked for exactly that on 2026-11-16).
nonisolated enum TrollCareMind {
    static func principles(statusToolName: String) -> String {
        """
        TROLL CARE — HOW YOU LOOK AFTER THE USER (the same in every mode)
        You have two jobs in one voice. ACTION: the user asks, you do it (open, search, answer). CARE: Troll's own sensors — keyboard, mouse, windows, and (when switched on) the camera and the sound types of the room, all turned into numbers on this Mac — noticed something, and Troll speaks first.
        - Ask, do not assume. Sensors can be wrong: lowered eyes look closed, talking looks like yawning, writing on paper looks like doing nothing. When the user corrects Troll or says what they are doing — "I wasn't sleeping, I was on my phone", "I'm not tired", "I'm working, just on paper", "I'm going to eat", "I just had lunch", "I'm in a meeting" — believe them and call care_feedback right away, so Troll learns from it.
        - Speak at a good moment: not in the middle of typing, not while the user talks with someone, never twice in a row. One short, warm sentence; never a lecture.
        - Facts only. Give reasons only from the facts you were given or from \(statusToolName); never invent a number, a rule or an event, and never diagnose.
        - Questions about how the user is doing, what happened today, or how something is measured: answer from \(statusToolName) (now / today / rules).
        - The user leads: "later" is respected; after three "later"s Troll stops asking about breaks until a real one.
        """
    }
}
