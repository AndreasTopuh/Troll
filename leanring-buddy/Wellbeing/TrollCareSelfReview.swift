//
//  TrollCareSelfReview.swift
//  leanring-buddy
//
//  Troll looking at how it cared for the user — the Hermes idea (review what
//  you did, keep what you learned) applied to Troll Care instead of tasks.
//
//  Once a day a language model reads yesterday's tagged care log (numbers
//  only: the sentences Troll said and the notes about the user's work are
//  left out) and answers with:
//    - lessons: plain sentences the user can read ("eye-rest notices before
//      10:00 were ignored 4 of 4 times"), and
//    - at most two small changes to a short list of settings.
//
//  Why a language model and not a trained model: with a few dozen events a
//  day a classifier cannot learn anything yet, but a language model can read
//  twenty lines and see a pattern. Why it is fenced in: it can also see a
//  pattern in three events that is not there. So —
//    - only the settings in `TrollCareAdjustableSetting`, each inside a range,
//    - one step per review, two changes per review,
//    - never a scenario switched off, never the "fell asleep" rule,
//    - everything it learned is listed in the Troll Care window and can be
//      forgotten with one button.
//
//  Pure and unit-tested (leanring-buddyTests/TrollWellbeingTests.swift).
//

import Foundation

/// The few numbers a review may move, each with its fence.
nonisolated enum TrollCareAdjustableSetting: String, CaseIterable, Codable, Sendable {
    case eyeRestMinutes
    case secondsBeforeSpeakingAfterNotice
    case minutesBetweenGentleReminders
    case secondsAwayBeforeGreeting
    case maximumFocusHoldMinutes

    var allowedRange: ClosedRange<Double> {
        switch self {
        case .eyeRestMinutes: return 15...40
        case .secondsBeforeSpeakingAfterNotice: return 60...600
        case .minutesBetweenGentleReminders: return 10...30
        case .secondsAwayBeforeGreeting: return 30...180
        case .maximumFocusHoldMinutes: return 5...20
        }
    }

    /// The most one review may move it.
    var largestStepPerReview: Double {
        switch self {
        case .eyeRestMinutes: return 5
        case .secondsBeforeSpeakingAfterNotice: return 60
        case .minutesBetweenGentleReminders: return 5
        case .secondsAwayBeforeGreeting: return 30
        case .maximumFocusHoldMinutes: return 5
        }
    }

    var meaning: String {
        switch self {
        case .eyeRestMinutes: return "minutes on the screen before the eye-rest reminder"
        case .secondsBeforeSpeakingAfterNotice: return "seconds a silent pill notice is given before Troll says it out loud"
        case .minutesBetweenGentleReminders: return "least minutes between two gentle reminders"
        case .secondsAwayBeforeGreeting: return "seconds away from the desk before Troll greets the user on return"
        case .maximumFocusHoldMinutes: return "longest minutes a reminder waits while the user is in deep focus"
        }
    }

    func value(in settings: TrollWellbeingSettings) -> Double {
        switch self {
        case .eyeRestMinutes: return Double(settings.eyeRestMinutes)
        case .secondsBeforeSpeakingAfterNotice: return settings.secondsAfterSilentNoticeBeforeSpeaking
        case .minutesBetweenGentleReminders: return Double(settings.minutesBetweenNudges)
        case .secondsAwayBeforeGreeting: return settings.awaySecondsBeforeWelcomeBack
        case .maximumFocusHoldMinutes: return Double(settings.maximumFocusHoldMinutes)
        }
    }

    func set(_ newValue: Double, in settings: inout TrollWellbeingSettings) {
        switch self {
        case .eyeRestMinutes: settings.eyeRestMinutes = Int(newValue)
        case .secondsBeforeSpeakingAfterNotice: settings.secondsAfterSilentNoticeBeforeSpeaking = newValue
        case .minutesBetweenGentleReminders: settings.minutesBetweenNudges = Int(newValue)
        case .secondsAwayBeforeGreeting: settings.awaySecondsBeforeWelcomeBack = newValue
        case .maximumFocusHoldMinutes: settings.maximumFocusHoldMinutes = Int(newValue)
        }
    }
}

/// What the reviewing model answered (before any fence is applied).
nonisolated struct TrollCareReview: Equatable, Sendable {
    struct ProposedAdjustment: Equatable, Sendable {
        let settingName: String
        let value: Double
        let reason: String
    }

    var lessons: [String] = []
    var proposedAdjustments: [ProposedAdjustment] = []
}

/// Everything Troll Care learned from its reviews, kept on disk.
nonisolated struct TrollCareLessons: Codable, Equatable, Sendable {
    struct Lesson: Codable, Equatable, Sendable {
        let date: Date
        let text: String
    }

    struct AppliedAdjustment: Codable, Equatable, Sendable {
        let date: Date
        let settingName: String
        let fromValue: Double
        let toValue: Double
        let reason: String
    }

    static let maximumLessonsKept = 12
    static let maximumLessonsPerReview = 3
    static let maximumAdjustmentsPerReview = 2
    static let maximumLessonCharacters = 220

    private(set) var lessons: [Lesson] = []
    private(set) var appliedAdjustments: [AppliedAdjustment] = []
    /// The learned value of each adjusted setting (raw name → value).
    private(set) var learnedValues: [String: Double] = [:]
    private(set) var lastReviewedDayKey: String?

    /// What the user told Troll about itself ("I wasn't sleeping, I was on
    /// my phone") — kept as a lesson, shown and used like the review's.
    mutating func recordUserFeedback(_ feedbackText: String, at date: Date) {
        let oneLineFeedback = feedbackText.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oneLineFeedback.isEmpty else { return }
        lessons.append(Lesson(date: date, text: String(oneLineFeedback.prefix(Self.maximumLessonCharacters))))
        if lessons.count > Self.maximumLessonsKept {
            lessons.removeFirst(lessons.count - Self.maximumLessonsKept)
        }
    }

    mutating func markReviewed(dayKey: String) {
        lastReviewedDayKey = dayKey
    }

    /// Keeps the lessons and applies the proposals that pass the fences:
    /// a known setting, inside its range, at most one step from where it is,
    /// at most two per review. Returns what was really changed.
    mutating func take(_ careReview: TrollCareReview, settings: inout TrollWellbeingSettings, at date: Date) -> [AppliedAdjustment] {
        for lessonText in careReview.lessons.prefix(Self.maximumLessonsPerReview) {
            let oneLineLesson = lessonText.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !oneLineLesson.isEmpty else { continue }
            lessons.append(Lesson(date: date, text: String(oneLineLesson.prefix(Self.maximumLessonCharacters))))
        }
        if lessons.count > Self.maximumLessonsKept {
            lessons.removeFirst(lessons.count - Self.maximumLessonsKept)
        }

        var adjustmentsMadeNow: [AppliedAdjustment] = []
        for proposedAdjustment in careReview.proposedAdjustments {
            guard adjustmentsMadeNow.count < Self.maximumAdjustmentsPerReview,
                  let adjustableSetting = TrollCareAdjustableSetting(rawValue: proposedAdjustment.settingName),
                  proposedAdjustment.value.isFinite,
                  !adjustmentsMadeNow.contains(where: { $0.settingName == proposedAdjustment.settingName }) else { continue }
            let currentValue = adjustableSetting.value(in: settings)
            let withinOneStep = min(max(proposedAdjustment.value, currentValue - adjustableSetting.largestStepPerReview), currentValue + adjustableSetting.largestStepPerReview)
            let withinRange = min(max(withinOneStep, adjustableSetting.allowedRange.lowerBound), adjustableSetting.allowedRange.upperBound)
            let newValue = withinRange.rounded()
            guard newValue != currentValue else { continue }
            adjustableSetting.set(newValue, in: &settings)
            learnedValues[adjustableSetting.rawValue] = newValue
            let appliedAdjustment = AppliedAdjustment(
                date: date,
                settingName: adjustableSetting.rawValue,
                fromValue: currentValue,
                toValue: newValue,
                reason: String(proposedAdjustment.reason.replacingOccurrences(of: "\n", with: " ").prefix(Self.maximumLessonCharacters))
            )
            adjustmentsMadeNow.append(appliedAdjustment)
            appliedAdjustments.append(appliedAdjustment)
        }
        if appliedAdjustments.count > Self.maximumLessonsKept {
            appliedAdjustments.removeFirst(appliedAdjustments.count - Self.maximumLessonsKept)
        }
        return adjustmentsMadeNow
    }

    /// At launch: the learned values go back into the settings (a value
    /// outside its range — an edited file — is ignored).
    func applyLearnedValues(to settings: inout TrollWellbeingSettings) {
        for (settingName, learnedValue) in learnedValues {
            guard let adjustableSetting = TrollCareAdjustableSetting(rawValue: settingName),
                  adjustableSetting.allowedRange.contains(learnedValue) else { continue }
            adjustableSetting.set(learnedValue, in: &settings)
        }
    }

    /// The user's "Forget" button: lessons gone, every adjusted setting back
    /// to how Troll ships.
    mutating func forgetEverything(settings: inout TrollWellbeingSettings) {
        let shippedSettings = TrollWellbeingSettings()
        for adjustableSetting in TrollCareAdjustableSetting.allCases {
            adjustableSetting.set(adjustableSetting.value(in: shippedSettings), in: &settings)
        }
        lessons = []
        appliedAdjustments = []
        learnedValues = [:]
    }
}

nonisolated enum TrollCareSelfReview {
    /// A day with fewer events than this teaches nothing.
    static let minimumLinesWorthReviewing = 6
    static let maximumLinesSent = 220

    /// Not part of how the user reacted: noise, Troll's own bookkeeping, and
    /// the notes that describe the user's work.
    private static let tagsLeftOut: Set<String> = [
        TrollCareLogTag.eyesStillClosed.rawValue, TrollCareLogTag.noted.rawValue, TrollCareLogTag.rehearsal.rawValue,
        TrollCareLogTag.started.rawValue, TrollCareLogTag.cameraOn.rawValue, TrollCareLogTag.cameraOff.rawValue,
        TrollCareLogTag.settingChanged.rawValue, TrollCareLogTag.learned.rawValue
    ]

    /// "08:41:27 [asked] scenario=dozing focus=70 …" — the time, the tag and
    /// the numbers of each care-log line. The sentence is dropped on purpose:
    /// nothing Troll said and nothing about the user's work leaves the Mac.
    static func reviewableLines(fromLogLines logLines: [String]) -> [String] {
        var reviewableLines: [String] = []
        for logLine in logLines {
            guard let parsedLine = TrollCareDailyRecap.parse(logLine: logLine), !tagsLeftOut.contains(parsedLine.tag),
                  let timeStart = logLine.firstIndex(of: "T") else { continue }
            let timeText = String(logLine[logLine.index(after: timeStart)...].prefix(8))
            var numbersText = ""
            if let numbersStart = logLine.range(of: " | ", options: .backwards) {
                numbersText = " " + String(logLine[numbersStart.upperBound...])
            }
            reviewableLines.append("\(timeText) [\(parsedLine.tag)]\(numbersText)")
        }
        return Array(reviewableLines.suffix(maximumLinesSent))
    }

    /// Once per day, and only for a day that has something to learn from.
    static func shouldReview(dayKey: String, lessons: TrollCareLessons, reviewableLineCount: Int) -> Bool {
        lessons.lastReviewedDayKey != dayKey && reviewableLineCount >= minimumLinesWorthReviewing
    }

    static let systemPrompt = """
    You review how Troll, an assistant on the user's Mac, cared for the user yesterday. Troll reminds them to rest: it asks questions, shows silent notices in a small pill, and says gentle sentences. You get the log of that day as lines "time [tag] numbers".
    Find at most 3 lessons about WHEN and HOW Troll should care for THIS user. Each lesson is one plain English sentence that names its evidence in numbers (for example "3 of 4 eye-rest notices before 10:00 were followed without a word"). Fewer than 3 similar events is not evidence: then write no lesson about it. No advice about the user's health, no praise, no guesses about feelings.
    You may also propose at most 2 changes to the settings listed in the message — only when the log clearly supports it, and only one step at a time. Never propose anything else.
    Reply with JSON only, nothing before or after it:
    {"lessons": ["..."], "adjustments": [{"setting": "<name from the list>", "value": <number>, "reason": "..."}]}
    Empty arrays are a good answer when the day shows nothing clear.
    """

    static func userMessage(dayKey: String, reviewableLines: [String], counts: TrollCareDailyRecap.Counts, deskMinutes: Int?, settings: TrollWellbeingSettings, lessons: TrollCareLessons) -> String {
        var messageParts = ["Day: \(dayKey)."]
        if let recapText = TrollCareDailyRecap.text(counts: counts, deskMinutes: deskMinutes) {
            messageParts.append(recapText.replacingOccurrences(of: "Troll Care yesterday: ", with: "In short: "))
        }
        let settingLines = TrollCareAdjustableSetting.allCases.map { adjustableSetting in
            "- \(adjustableSetting.rawValue): now \(Int(adjustableSetting.value(in: settings))), allowed \(Int(adjustableSetting.allowedRange.lowerBound))–\(Int(adjustableSetting.allowedRange.upperBound)), largest step \(Int(adjustableSetting.largestStepPerReview)) — \(adjustableSetting.meaning)"
        }
        messageParts.append("Settings you may adjust:\n" + settingLines.joined(separator: "\n"))
        let relevantTags: [TrollCareLogTag] = [.asked, .answered, .noticeShown, .heeded, .said, .held, .wentQuiet, .eyesClosed, .eyeClosureEnded, .yawn, .typingFatigue, .headDown, .steppedAway, .cameBack, .breakStarted, .breakEnded, .postponed, .napStarted, .napOver]
        messageParts.append("Tags:\n" + relevantTags.map { "- \($0.rawValue): \($0.meaning)" }.joined(separator: "\n"))
        if !lessons.lessons.isEmpty {
            messageParts.append("Lessons Troll already keeps (do not repeat them; contradict one only with clear numbers):\n" + lessons.lessons.suffix(6).map { "- \($0.text)" }.joined(separator: "\n"))
        }
        messageParts.append("Log:\n" + reviewableLines.joined(separator: "\n"))
        return messageParts.joined(separator: "\n\n")
    }

    /// Reads the model's JSON (also when it wrapped it in a code fence or a
    /// sentence). nil = no usable answer.
    static func parse(modelReply: String) -> TrollCareReview? {
        guard let jsonStart = modelReply.firstIndex(of: "{"), let jsonEnd = modelReply.lastIndex(of: "}"), jsonStart < jsonEnd,
              let jsonData = String(modelReply[jsonStart...jsonEnd]).data(using: .utf8),
              let replyObject = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { return nil }
        var careReview = TrollCareReview()
        careReview.lessons = (replyObject["lessons"] as? [Any] ?? []).compactMap { $0 as? String }
        for adjustmentObject in (replyObject["adjustments"] as? [Any] ?? []) {
            guard let adjustmentFields = adjustmentObject as? [String: Any],
                  let settingName = adjustmentFields["setting"] as? String,
                  let value = (adjustmentFields["value"] as? NSNumber)?.doubleValue else { continue }
            careReview.proposedAdjustments.append(TrollCareReview.ProposedAdjustment(
                settingName: settingName,
                value: value,
                reason: adjustmentFields["reason"] as? String ?? ""
            ))
        }
        return careReview
    }

    /// "eyeRestMinutes 20 → 25: …" for the log and the Troll Care window.
    static func describe(_ appliedAdjustment: TrollCareLessons.AppliedAdjustment) -> String {
        let meaning = TrollCareAdjustableSetting(rawValue: appliedAdjustment.settingName)?.meaning ?? appliedAdjustment.settingName
        let reasonText = appliedAdjustment.reason.isEmpty ? "" : " — \(appliedAdjustment.reason)"
        return "\(meaning): \(Int(appliedAdjustment.fromValue)) → \(Int(appliedAdjustment.toValue))\(reasonText)"
    }
}
