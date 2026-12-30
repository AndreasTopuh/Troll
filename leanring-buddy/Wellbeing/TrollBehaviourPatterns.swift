//
//  TrollBehaviourPatterns.swift
//  leanring-buddy
//
//  Reading behaviour from what the Mac already notices — how the user moves
//  between windows, whether they look stuck, the rhythm of their day, and
//  the sounds of the room — turned into numbers the coach, the Troll Care
//  window and the voice model can use. Pure and unit-tested.
//
//  The user asked for these on 2026-11-16 ("two tabs back and forth is one
//  session; WhatsApp again and again or YouTube is distraction — use fuzzy";
//  "confused, looking for a way out"; "people sleep around 22–23 and wake
//  at 6–7 — validate when it does not fit"; "a spectrogram pattern: singing,
//  yawning, talking with people").
//

import Foundation

// MARK: - Fuzzy helpers

/// Small fuzzy-logic building blocks: degrees between 0 (not at all) and 1 (fully).
nonisolated enum TrollFuzzy {
    /// 0 at or below `low`, 1 at or above `high`, a straight line between.
    static func rising(_ value: Double, from low: Double, to high: Double) -> Double {
        guard high > low else { return value >= high ? 1 : 0 }
        return max(0, min(1, (value - low) / (high - low)))
    }

    static func and(_ firstDegree: Double, _ secondDegree: Double) -> Double { min(firstDegree, secondDegree) }
    static func or(_ firstDegree: Double, _ secondDegree: Double) -> Double { max(firstDegree, secondDegree) }
    static func not(_ degree: Double) -> Double { 1 - degree }
}

// MARK: - Window switching

/// How the user moved between windows in the last ten minutes.
nonisolated struct TrollWindowSwitching: Equatable, Sendable {
    var switches = 0
    var switchesPerMinute: Double = 0
    /// Different app + window-title places visited.
    var distinctPlaces = 0
    /// Share of the switches that went back and forth between the same two
    /// places (two tabs that belong together = one working session).
    var topPairShare: Double = 0
    /// Times a messaging app (WhatsApp, Telegram…) was opened.
    var messagingChecks = 0
    /// Visits to places that look like looking for help (search, Q&A, AI chats, errors).
    var helpVisits = 0
    /// 0…1: many places, fast switching, no pair that belongs together.
    var scatteredDegree: Double = 0
    /// The app(s) of the current session: switching between them is one piece of work.
    var sessionApplicationNames: Set<String> = []

    static let none = TrollWindowSwitching()
}

nonisolated enum TrollWindowSwitchingAnalyzer {
    static let windowMinutes: Double = 10
    /// Matched against the app name only (titles mention these words too often).
    static let messagingApplicationKeywords = ["whatsapp", "telegram", "messages", "discord", "slack", "messenger", "signal", "wechat"]
    /// Matched against app name + window title.
    static let helpSeekingKeywords = ["google search", "stack overflow", "stackoverflow", "chatgpt", "claude", "perplexity", "how to", "error", "exception", "not working", "github issue", "forum", "tutorial"]
    static let scatteredFromDegree = 0.6

    static func isMessaging(applicationName: String) -> Bool {
        let lowercasedApplicationName = applicationName.lowercased()
        return messagingApplicationKeywords.contains { lowercasedApplicationName.contains($0) }
    }

    static func isHelpSeeking(applicationName: String, windowTitle: String) -> Bool {
        let searchedText = (applicationName + " " + windowTitle).lowercased()
        return helpSeekingKeywords.contains { searchedText.contains($0) }
    }

    static func analyze(visits: [TrollAppTimeTracker.Visit], now: Date) -> TrollWindowSwitching {
        let windowStartDate = now.addingTimeInterval(-windowMinutes * 60)
        let recentVisits = visits.filter { $0.lastSeenDate >= windowStartDate && $0.startDate <= now }
        guard let firstVisit = recentVisits.first else { return .none }

        func placeKey(_ visit: TrollAppTimeTracker.Visit) -> String {
            visit.applicationName + "\u{1F}" + visit.windowTitle
        }

        var switching = TrollWindowSwitching()
        var switchCountsByPair: [String: Int] = [:]
        var secondsByApplicationName: [String: TimeInterval] = [:]
        var pairApplicationNames: [String: Set<String>] = [:]
        for (visitIndex, visit) in recentVisits.enumerated() {
            secondsByApplicationName[visit.applicationName, default: 0] += max(0, min(visit.lastSeenDate, now).timeIntervalSince(max(visit.startDate, windowStartDate)))
            if isMessaging(applicationName: visit.applicationName), visit.startDate >= windowStartDate { switching.messagingChecks += 1 }
            if isHelpSeeking(applicationName: visit.applicationName, windowTitle: visit.windowTitle), visit.startDate >= windowStartDate { switching.helpVisits += 1 }
            guard visitIndex > 0 else { continue }
            let previousVisit = recentVisits[visitIndex - 1]
            guard placeKey(previousVisit) != placeKey(visit) else { continue }
            switching.switches += 1
            // Between two apps the pair is the two apps (a search changes the
            // tab title every time, it is still "the editor and the browser");
            // inside one app it is the two tabs or windows.
            let isSameApplication = previousVisit.applicationName == visit.applicationName
            let pairKey = (isSameApplication ? [placeKey(previousVisit), placeKey(visit)] : [previousVisit.applicationName, visit.applicationName])
                .sorted()
                .joined(separator: "\u{1E}")
            switchCountsByPair[pairKey, default: 0] += 1
            pairApplicationNames[pairKey] = [previousVisit.applicationName, visit.applicationName]
        }
        switching.distinctPlaces = Set(recentVisits.map(placeKey)).count
        let observedMinutes = max(1, min(windowMinutes, now.timeIntervalSince(max(firstVisit.startDate, windowStartDate)) / 60))
        switching.switchesPerMinute = Double(switching.switches) / observedMinutes
        if switching.switches >= 3, let busiestPair = switchCountsByPair.max(by: { $0.value < $1.value }) {
            switching.topPairShare = Double(busiestPair.value) / Double(switching.switches)
            if switching.topPairShare >= 0.6, let busiestPairApplicationNames = pairApplicationNames[busiestPair.key] {
                switching.sessionApplicationNames = busiestPairApplicationNames
            }
        }
        if switching.sessionApplicationNames.isEmpty, let mostUsedApplication = secondsByApplicationName.max(by: { $0.value < $1.value }) {
            switching.sessionApplicationNames = [mostUsedApplication.key]
        }
        // Fuzzy rule: scattered = switching fast AND many places AND NOT one pair that belongs together.
        let switchingFast = TrollFuzzy.rising(switching.switchesPerMinute, from: 1, to: 4)
        let manyPlaces = TrollFuzzy.rising(Double(switching.distinctPlaces), from: 3, to: 7)
        // Fully one session once 70 % of the switches are the same pair (as in TrollStuckEstimator).
        let oneSession = TrollFuzzy.rising(switching.topPairShare, from: 0.4, to: 0.7)
        switching.scatteredDegree = TrollFuzzy.and(TrollFuzzy.and(switchingFast, manyPlaces), TrollFuzzy.not(oneSession))
        return switching
    }
}

// MARK: - Stuck ("confused, looking for a way out")

/// Signs that the user is stuck on something: searching for help, going
/// back and forth between the work and somewhere else, and correcting more
/// than usual. Research on programmers' difficulty (e.g. Carter & Dewan)
/// used the same kind of signals: navigation instead of editing, many
/// deletions, help look-ups.
nonisolated enum TrollStuckEstimator {
    static let stuckFromDegree = 0.6

    /// 0…1 for the last ten minutes. `correctionRatio` = this user's recent
    /// share of Delete presses ÷ their usual share (nil = not known yet).
    static func degree(switching: TrollWindowSwitching, correctionRatio: Double?, isAtTheDesk: Bool) -> Double {
        guard isAtTheDesk else { return 0 }
        let searching = TrollFuzzy.rising(Double(switching.helpVisits), from: 1, to: 4)
        let backAndForth = TrollFuzzy.and(
            TrollFuzzy.rising(switching.topPairShare, from: 0.4, to: 0.7),
            TrollFuzzy.rising(switching.switchesPerMinute, from: 0.3, to: 1.0)
        )
        let correctingMore = correctionRatio.map { TrollFuzzy.rising($0, from: 1.3, to: 2.0) } ?? 0
        // Any two of the three together.
        return TrollFuzzy.or(
            TrollFuzzy.or(TrollFuzzy.and(searching, backAndForth), TrollFuzzy.and(searching, correctingMore)),
            TrollFuzzy.and(backAndForth, correctingMore)
        )
    }
}

// MARK: - The rhythm of the day

/// When this user's days start and end at the Mac — learned, so the late-
/// night check can follow their own pattern (but never later than 23:00:
/// adults' usual sleep starts around 22–23).
nonisolated struct TrollDayRhythm: Codable, Equatable, Sendable {
    struct Day: Codable, Equatable, Sendable {
        let dayKey: String
        /// Minutes after midnight of the day it belongs to; past midnight
        /// counts on (00:30 → 1470), because a day here runs from 04:00 to 04:00.
        var firstActiveMinute: Int
        var lastActiveMinute: Int
        var activeSeconds: TimeInterval
    }

    static let dayStartHour = 4
    static let daysRemembered = 14
    static let daysNeededToLearn = 3
    /// A day with less time at the Mac than this says nothing about bedtime.
    static let activeSecondsForAFullDay: TimeInterval = 2 * 60 * 60
    static let defaultLateNightStartMinute = 22 * 60
    static let earliestLateNightStartMinute = 21 * 60
    static let latestLateNightStartMinute = 23 * 60

    private(set) var days: [Day] = []

    private static func dayKeyAndMinute(for date: Date, calendar: Calendar) -> (dayKey: String, minute: Int) {
        let shiftedDate = date.addingTimeInterval(-Double(dayStartHour) * 3600)
        let timeComponents = calendar.dateComponents([.hour, .minute], from: shiftedDate)
        let minuteAfterDayStart = (timeComponents.hour ?? 0) * 60 + (timeComponents.minute ?? 0)
        return (TrollCareScenarioTally.dayKey(for: shiftedDate, calendar: calendar), minuteAfterDayStart + dayStartHour * 60)
    }

    /// Called on every check while the user is at the Mac.
    mutating func recordActivity(at date: Date, seconds: TimeInterval, calendar: Calendar = .current) {
        let (dayKey, minute) = Self.dayKeyAndMinute(for: date, calendar: calendar)
        if let todayIndex = days.firstIndex(where: { $0.dayKey == dayKey }) {
            days[todayIndex].firstActiveMinute = min(days[todayIndex].firstActiveMinute, minute)
            days[todayIndex].lastActiveMinute = max(days[todayIndex].lastActiveMinute, minute)
            days[todayIndex].activeSeconds += max(0, seconds)
        } else {
            days.append(Day(dayKey: dayKey, firstActiveMinute: minute, lastActiveMinute: minute, activeSeconds: max(0, seconds)))
            if days.count > Self.daysRemembered { days.removeFirst(days.count - Self.daysRemembered) }
        }
    }

    /// Complete days only: today is still going.
    private func fullPastDays(now: Date, calendar: Calendar) -> [Day] {
        let todayKey = Self.dayKeyAndMinute(for: now, calendar: calendar).dayKey
        return days.filter { $0.dayKey != todayKey && $0.activeSeconds >= Self.activeSecondsForAFullDay }
    }

    private static func median(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[values.count / 2]
    }

    /// When the user usually stops (minutes, past midnight counts on), nil until known.
    func usualLastActiveMinute(now: Date, calendar: Calendar = .current) -> Int? {
        let pastDays = fullPastDays(now: now, calendar: calendar)
        guard pastDays.count >= Self.daysNeededToLearn else { return nil }
        return Self.median(pastDays.map(\.lastActiveMinute))
    }

    func usualFirstActiveMinute(now: Date, calendar: Calendar = .current) -> Int? {
        let pastDays = fullPastDays(now: now, calendar: calendar)
        guard pastDays.count >= Self.daysNeededToLearn else { return nil }
        return Self.median(pastDays.map(\.firstActiveMinute))
    }

    /// Late night starts half an hour before this user usually stops — between 21:00 and 23:00.
    func lateNightStartMinute(now: Date, calendar: Calendar = .current) -> Int {
        guard let usualLastActiveMinute = usualLastActiveMinute(now: now, calendar: calendar) else { return Self.defaultLateNightStartMinute }
        return max(Self.earliestLateNightStartMinute, min(Self.latestLateNightStartMinute, usualLastActiveMinute - 30))
    }

    static func clockText(minute: Int) -> String {
        let minuteOfDay = ((minute % (24 * 60)) + 24 * 60) % (24 * 60)
        return String(format: "%02d:%02d", minuteOfDay / 60, minuteOfDay % 60)
    }
}

// MARK: - Sounds of the room

/// What Apple's built-in sound classifier (a network over log-mel
/// spectrograms, on this Mac) heard — grouped into what matters for care.
/// No "yawn" label exists in it: yawns stay with the camera.
nonisolated enum TrollSoundKind: String, CaseIterable, Codable, Sendable {
    case talking
    case singing
    case laughing
    case sighing
    case coughing
    case eating
    case snoring
    case music
    case phoneRinging
    case typing
    case quiet

    /// Classifier label → kind, with the least confidence that counts.
    static let labelGroups: [(kind: TrollSoundKind, labels: [String], minimumConfidence: Double)] = [
        (.talking, ["speech", "chatter", "whispering", "shout", "children_shouting", "crowd"], 0.6),
        (.singing, ["singing", "choir_singing", "humming", "whistling", "rapping", "yodeling"], 0.5),
        (.laughing, ["laughter", "giggling", "chuckle_chortle", "snicker", "belly_laugh", "baby_laughter"], 0.6),
        (.sighing, ["sigh", "gasp", "breathing"], 0.6),
        (.coughing, ["cough", "sneeze", "nose_blowing", "throat_clearing"], 0.6),
        (.eating, ["chewing", "biting", "slurp", "burp", "hiccup"], 0.5),
        (.snoring, ["snoring"], 0.6),
        (.music, ["music"], 0.6),
        (.phoneRinging, ["telephone", "telephone_bell_ringing", "ringtone"], 0.6),
        (.typing, ["typing", "typing_computer_keyboard"], 0.6),
        (.quiet, ["silence"], 0.7)
    ]

    /// The strongest kind in one classification window, nil = nothing clear.
    static func bestKind(fromClassifications classifications: [(label: String, confidence: Double)]) -> (kind: TrollSoundKind, confidence: Double)? {
        var bestMatch: (kind: TrollSoundKind, confidence: Double)?
        for classification in classifications {
            guard let labelGroup = labelGroups.first(where: { $0.labels.contains(classification.label) }),
                  classification.confidence >= labelGroup.minimumConfidence else { continue }
            if bestMatch.map({ classification.confidence > $0.confidence }) ?? true {
                bestMatch = (labelGroup.kind, classification.confidence)
            }
        }
        return bestMatch
    }

    var title: String {
        switch self {
        case .talking: return "Talking"
        case .singing: return "Singing / humming"
        case .laughing: return "Laughing"
        case .sighing: return "Sighing"
        case .coughing: return "Coughing / sneezing"
        case .eating: return "Eating"
        case .snoring: return "Snoring"
        case .music: return "Music"
        case .phoneRinging: return "Phone ringing"
        case .typing: return "Typing"
        case .quiet: return "Quiet"
        }
    }

    var systemIconName: String {
        switch self {
        case .talking: return "bubble.left.and.bubble.right"
        case .singing: return "music.mic"
        case .laughing: return "face.smiling"
        case .sighing: return "wind"
        case .coughing: return "allergens"
        case .eating: return "fork.knife"
        case .snoring: return "zzz"
        case .music: return "music.note"
        case .phoneRinging: return "phone"
        case .typing: return "keyboard"
        case .quiet: return "speaker.slash"
        }
    }
}

/// The last hour of what was heard, as a timeline (like a coarse
/// spectrogram of the room's activity) and as the few signals care uses.
nonisolated struct TrollSoundTimeline: Equatable, Sendable {
    struct Moment: Equatable, Sendable {
        let date: Date
        let kind: TrollSoundKind
    }

    static let keptSeconds: TimeInterval = 60 * 60
    /// Each classification window stands for this many seconds (the hop
    /// between overlapping windows).
    let secondsPerMoment: TimeInterval
    private(set) var moments: [Moment] = []

    init(secondsPerMoment: TimeInterval = 0.75) {
        self.secondsPerMoment = secondsPerMoment
    }

    mutating func record(_ kind: TrollSoundKind, at date: Date) {
        moments.append(Moment(date: date, kind: kind))
        if let firstMoment = moments.first, date.timeIntervalSince(firstMoment.date) > Self.keptSeconds {
            moments.removeAll { date.timeIntervalSince($0.date) > Self.keptSeconds }
        }
    }

    /// Seconds of `kind` heard within the last `lastSeconds`.
    func seconds(of kind: TrollSoundKind, inLast lastSeconds: TimeInterval, now: Date) -> TimeInterval {
        Double(moments.filter { $0.kind == kind && now.timeIntervalSince($0.date) <= lastSeconds }.count) * secondsPerMoment
    }

    /// Separate occurrences (a cough, a sneeze): moments closer than 2 s are one.
    func occurrences(of kind: TrollSoundKind, inLast lastSeconds: TimeInterval, now: Date) -> Int {
        var occurrenceCount = 0
        var previousDate: Date?
        for moment in moments where moment.kind == kind && now.timeIntervalSince(moment.date) <= lastSeconds {
            if previousDate.map({ moment.date.timeIntervalSince($0) > 2 }) ?? true { occurrenceCount += 1 }
            previousDate = moment.date
        }
        return occurrenceCount
    }

    /// What is mostly heard over the last few seconds (quiet excluded), nil = nothing clear.
    func currentKind(now: Date, lastSeconds: TimeInterval = 6) -> TrollSoundKind? {
        let recentKinds = moments.filter { now.timeIntervalSince($0.date) <= lastSeconds && $0.kind != .quiet }.map(\.kind)
        guard !recentKinds.isEmpty else { return nil }
        let countsByKind = Dictionary(grouping: recentKinds, by: { $0 }).mapValues(\.count)
        guard let mostHeard = countsByKind.max(by: { $0.value < $1.value }),
              Double(mostHeard.value) >= Double(recentKinds.count) / 2 else { return nil }
        return mostHeard.key
    }

    /// The room for the Troll Care window: for each column of the last
    /// `minutes`, the share of time each kind was heard (0…1).
    func lanes(now: Date, minutes: Int, columns: Int) -> [TrollSoundKind: [Double]] {
        guard minutes > 0, columns > 0 else { return [:] }
        let secondsPerColumn = Double(minutes) * 60 / Double(columns)
        var lanes: [TrollSoundKind: [Double]] = [:]
        for moment in moments {
            let ageSeconds = now.timeIntervalSince(moment.date)
            guard ageSeconds >= 0, ageSeconds < Double(minutes) * 60, moment.kind != .quiet else { continue }
            let columnIndex = columns - 1 - Int(ageSeconds / secondsPerColumn)
            guard columnIndex >= 0 else { continue }
            var lane = lanes[moment.kind] ?? Array(repeating: 0, count: columns)
            lane[columnIndex] = min(1, lane[columnIndex] + secondsPerMoment / secondsPerColumn)
            lanes[moment.kind] = lane
        }
        return lanes
    }
}

/// What the sounds mean for care right now.
nonisolated struct TrollSoundSignals: Equatable, Sendable {
    /// Someone is talking in the room (or on a call) and it is not a
    /// conversation with Troll: Troll waits, like during a meeting.
    var isConversationInTheRoom = false
    /// Talking, singing or laughing in the last seconds: whoever does that is awake.
    var isAudiblyAwake = false
    var isSinging = false
    var isEating = false
    var isSnoring = false
    var coughsInHalfAnHour = 0
    var currentKind: TrollSoundKind?

    static let silent = TrollSoundSignals()

    static let talkingSecondsForAConversation: TimeInterval = 15
    static let conversationLookBackSeconds: TimeInterval = 45
    static let eatingSecondsForAMeal: TimeInterval = 20

    static func read(_ soundTimeline: TrollSoundTimeline, now: Date, isTalkingWithTroll: Bool) -> TrollSoundSignals {
        var soundSignals = TrollSoundSignals()
        soundSignals.isConversationInTheRoom = !isTalkingWithTroll
            && soundTimeline.seconds(of: .talking, inLast: conversationLookBackSeconds, now: now) >= talkingSecondsForAConversation
        let recentLivelySeconds = soundTimeline.seconds(of: .talking, inLast: 8, now: now)
            + soundTimeline.seconds(of: .singing, inLast: 8, now: now)
            + soundTimeline.seconds(of: .laughing, inLast: 8, now: now)
        soundSignals.isAudiblyAwake = recentLivelySeconds >= 1.5
        soundSignals.isSinging = soundTimeline.seconds(of: .singing, inLast: 30, now: now) >= 6
        soundSignals.isEating = soundTimeline.seconds(of: .eating, inLast: 180, now: now) >= eatingSecondsForAMeal
        soundSignals.isSnoring = soundTimeline.seconds(of: .snoring, inLast: 30, now: now) >= 10
        soundSignals.coughsInHalfAnHour = soundTimeline.occurrences(of: .coughing, inLast: 30 * 60, now: now)
        soundSignals.currentKind = soundTimeline.currentKind(now: now)
        return soundSignals
    }
}

// MARK: - What the user tells Troll about themselves

/// "That was wrong" — what the sensors thought, corrected by the user.
nonisolated enum TrollCareCorrection: String, CaseIterable, Sendable {
    case notSleeping = "not_sleeping"
    case onPhone = "on_phone"
    case notTired = "not_tired"
    case notDistracted = "not_distracted"
    case workingOffScreen = "working_off_screen"
    case none = "none"

    var meaning: String {
        switch self {
        case .notSleeping: return "awake, not asleep"
        case .onPhone: return "on the phone, not asleep"
        case .notTired: return "not tired"
        case .notDistracted: return "not distracted (it was work or a chosen pause)"
        case .workingOffScreen: return "working off the screen (paper, thinking)"
        case .none: return ""
        }
    }
}

/// What the user is doing, going to do, or just did.
nonisolated enum TrollCareActivity: String, CaseIterable, Sendable {
    case meal
    case rest = "break"
    case meeting
    case call
    case errand
    case sleep
    case other
    case none

    func name(replyInIndonesian: Bool) -> String {
        switch self {
        case .meal: return replyInIndonesian ? "makan" : "your meal"
        case .rest: return replyInIndonesian ? "istirahat" : "your break"
        case .meeting: return replyInIndonesian ? "rapat" : "your meeting"
        case .call: return replyInIndonesian ? "telepon" : "your call"
        case .errand: return replyInIndonesian ? "urusan" : "your errand"
        case .sleep: return replyInIndonesian ? "tidur" : "your sleep"
        case .other, .none: return replyInIndonesian ? "kegiatan" : "what you were doing"
        }
    }
}

nonisolated enum TrollCareActivityTiming: String, CaseIterable, Sendable {
    case leavingNow = "leaving_now"
    case doingNow = "doing_now"
    case justFinished = "just_finished"
}

nonisolated enum TrollCareFeedback {
    /// While in a meeting or on a call (said by the user) Troll stays quiet this long.
    static let quietMinutesForMeetingOrCall = 30
    /// A "going to eat" said before leaving counts for a return within this.
    static let secondsADeclaredActivityLasts: TimeInterval = 4 * 60 * 60

    /// The lesson kept from it, e.g. "You told Troll (10:03): on the phone,
    /// not asleep — “I was looking at my phone”."
    static func lessonText(correction: TrollCareCorrection, activity: TrollCareActivity, timing: TrollCareActivityTiming?, note: String, timeText: String) -> String? {
        var saidParts: [String] = []
        if correction != .none { saidParts.append(correction.meaning) }
        if activity != .none {
            let activityName = activity == .rest ? "a break" : activity.rawValue
            switch timing {
            case .leavingNow: saidParts.append("going for \(activityName)")
            case .justFinished: saidParts.append("just back from \(activityName)")
            case .doingNow, .none: saidParts.append("doing: \(activityName)")
            }
        }
        guard !saidParts.isEmpty else { return nil }
        let trimmedNote = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let noteText = trimmedNote.isEmpty ? "" : " — “\(trimmedNote.prefix(120))”"
        return "You told Troll (\(timeText)): \(saidParts.joined(separator: ", "))\(noteText)."
    }
}

// MARK: - Coming back

nonisolated enum TrollReturnSentences {
    /// A break this long around a meal time is counted as the meal — and asked about.
    static let minutesAwayThatCanBeAMeal = 15

    /// "Welcome back, sir — were you having lunch?" (a "no" un-learns it).
    static func mealQuestion(meal: TrollMeal, replyInIndonesian: Bool) -> String {
        replyInIndonesian
            ? "Selamat datang kembali, Pak. Tadi \(meal.name(replyInIndonesian: true))?"
            : "Welcome back, sir. Were you having \(meal.name(replyInIndonesian: false))?"
    }

    static func mealPillQuestion(meal: TrollMeal, replyInIndonesian: Bool) -> String {
        replyInIndonesian ? "Tadi \(meal.name(replyInIndonesian: true))?" : "Was that \(meal.name(replyInIndonesian: false))?"
    }

    /// The user said where they were going: no question, a greeting that knows.
    static func backFromSentence(activity: TrollCareActivity, replyInIndonesian: Bool) -> String {
        if activity == .meal {
            return replyInIndonesian ? "Selamat datang kembali, Pak. Semoga makannya enak." : "Welcome back, sir. Hope the meal was good."
        }
        return replyInIndonesian
            ? "Selamat datang kembali dari \(activity.name(replyInIndonesian: true)), Pak."
            : "Welcome back from \(activity.name(replyInIndonesian: false)), sir."
    }
}
