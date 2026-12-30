//
//  TrollWellbeingMonitor.swift
//  leanring-buddy
//
//  Troll looking after the person at the Mac. Every 5 seconds it reads the
//  local signals — keyboard and mouse (separately, TrackerMode's formulas),
//  screen lock, frontmost window and (if "Notice tiredness" is on) the
//  camera's face readings — and feeds them to TrollWellbeingCoach. A long eye
//  closure triggers a check at once instead of waiting for the next tick.
//
//  When a reminder is due, the fast cloud model (Haiku, a fraction of a cent)
//  writes one or two caring sentences from what the user was working on and
//  how they answered before; Troll says them and asks "break?" with the
//  pill's ✓ / ✕ or a spoken yes/no (in a live realtime conversation Gemini
//  asks it). Every answer is kept (care-history.json) and Troll learns from
//  it — e.g. reminding at the time the user actually stops.
//
//  Accepting a break saves a "where you left off" note to today's journal,
//  and Troll reads it back when the user returns.
//
//  No model ever sees the camera: only numbers (focus score, eye-closure
//  episodes) and window titles reach a prompt. The Troll Care window
//  (TrollCareDashboard.swift) shows all of it live.
//

import AppKit
import ApplicationServices
import AVFoundation
import Combine
import IOKit.ps
import Network
import CoreGraphics

/// Who speaks Troll Care's checks in Realtime mode: Gemini Live (same voice
/// as conversations, hears the answer itself) or Fish Audio (says the exact
/// sentence; Apple Speech hears the answer).
enum TrollCareVoice: String {
    case gemini
    case fishAudio
}

@MainActor
final class TrollWellbeingMonitor: ObservableObject {
    static let shared = TrollWellbeingMonitor()

    static let remindersEnabledDefaultsKey = "trollBreakRemindersEnabled"
    static let cameraEnabledDefaultsKey = "trollTirednessCameraEnabled"
    static let sittingLimitMinutesDefaultsKey = "trollBreakReminderMinutes"
    /// Set when the user picks the minutes themselves; learning then stops.
    static let sittingLimitSetByUserDefaultsKey = "trollBreakReminderMinutesSetByUser"
    /// The nap Troll offers when the user looks tired (the user asked for 5;
    /// research favours ~10 — changeable in Troll Care).
    static let napMinutesDefaultsKey = "trollNapMinutes"
    static let careVoiceDefaultsKey = "trollCareVoice"
    static var careVoice: TrollCareVoice {
        TrollCareVoice(rawValue: UserDefaults.standard.string(forKey: careVoiceDefaultsKey) ?? "") ?? .gemini
    }

    static var napMinutes: Int {
        let savedNapMinutes = UserDefaults.standard.integer(forKey: napMinutesDefaultsKey)
        return savedNapMinutes >= 1 ? savedNapMinutes : 5
    }
    static let secondsBetweenChecks: TimeInterval = 5
    /// A camera reading older than this means "camera has nothing to say".
    static let cameraReadingStaleAfterSeconds: TimeInterval = 3
    static let recentWorkWindowInSeconds: TimeInterval = 45 * 60
    static let maximumFocusTimelinePoints = 720 // one hour at one point per 5 s
    static let maximumCareLogLines = 120
    static var careHistoryFileURL: URL {
        TrollDailyMemory.memoryDirectoryURL.appendingPathComponent("care-history.json")
    }
    /// Raw values of the scenarios the user switched off (Troll Care window).
    static let disabledScenariosDefaultsKey = "trollCareDisabledScenarios"
    /// How often each scenario happened today.
    static var scenarioTallyFileURL: URL {
        TrollDailyMemory.memoryDirectoryURL.appendingPathComponent("care-scenarios-today.json")
    }
    /// Numbers-only rows for training a personal model later (one JSON per line).
    static var careDatasetFileURL: URL {
        TrollDailyMemory.memoryDirectoryURL.appendingPathComponent(TrollCareDataset.fileName)
    }

    @Published private(set) var areRemindersEnabled: Bool
    @Published private(set) var isCameraEnabled: Bool
    /// One line for the panel: "Sitting 12 min · reminder at 30".
    @Published private(set) var panelStatusText = ""
    /// One line for the panel's camera row.
    @Published private(set) var cameraStatusText = ""
    /// True while the camera is actually running — drives the eye in the
    /// pill and the dot on the menu-bar icon, so the user always sees it.
    @Published private(set) var isCameraWatching = false
    /// Set when the camera starts; the next greeting mentions it once.
    private var shouldMentionCameraInNextGreeting = false

    /// Live data for the Troll Care window; only updated while it is open.
    let dashboardModel = TrollCareDashboardModel()
    /// The face outline, eyes and head angles for the HUD overlay — its own
    /// object so 8 updates a second redraw only the overlay, not the panels.
    let faceTrackingModel = TrollFaceTrackingModel()
    private let networkPathMonitor = NWPathMonitor()
    private var isNetworkPathMonitorStarted = false
    private var isOnline = true
    private var usesWiFi = false
    var isDashboardOpen = false {
        didSet {
            if isDashboardOpen { refreshDashboard(now: Date()) }
            // The side bar steps aside for the window and comes back when it closes.
            refreshEdgeBar(now: Date(), isScreenLocked: false)
        }
    }
    /// The Troll Care window is open but minimised into the Dock: hidden, so the side bar shows.
    var isCareWindowMinimised = false {
        didSet { refreshEdgeBar(now: Date(), isScreenLocked: false) }
    }

    // Filled in by CompanionManager.startWellbeingCare().
    var isTrollFreeToTalk: () -> Bool = { false }
    /// Looser, for "fell asleep" and the nap wake-up: Troll may interrupt its
    /// own work for these, just not talk over itself or another question.
    var isTrollFreeForUrgentCheck: () -> Bool = { false }
    /// What Troll Care wants said goes out as a marked message — what to
    /// say, why (the facts), what next — so the voice and the log agree.
    var askUserYesNo: ((_ careMessage: TrollCareMessage, _ pillQuestion: String) async -> TrollCareAnswer)?
    var speak: ((TrollCareMessage) -> Void)?
    private var careStateTracker = TrollCareStateTracker()

    /// One sentence without a question.
    private func sayToUser(_ sentence: String, facts: String? = nil) {
        speak?(TrollCareMessage(kind: .say, sentence: sentence, facts: facts))
    }
    /// A few words for the pill under the notch (readable with the sound off).
    var showPillNotice: ((String) -> Void)?
    var replyInIndonesian: () -> Bool = { false }
    /// nil = no model (Local brain): fixed sentences instead, free and instant.
    var careWriterEndpoint: () -> AgentEndpoint? = { nil }

    private var wellbeingCoach: TrollWellbeingCoach
    private var attentionAnalyzer = TrollAttentionAnalyzer()
    private var appTimeTracker = TrollAppTimeTracker()
    private let presenceCamera = TrollPresenceCamera()
    private var isCameraRunning = false
    private var isCameraStarting = false
    /// Why the camera could not start; shown until the switch is flipped again.
    private var cameraProblemText: String?
    private var latestAttentionResult: TrollAttentionResult?
    private var latestFaceReading: TrollFaceReading?
    private var drowsinessLevelsSinceLastCheck: [TrollDrowsinessLevel] = []
    private var yawnsSinceLastCheck = 0
    /// Last 3-second step of the running eye closure already written to the log.
    private var lastLoggedClosureProgressStep = 0
    private var lastLateNightSuggestionDate: Date?
    private var wakeUpFollowUpTask: Task<Void, Never>?
    private var lastPeriodicDatasetRowDate: Date?
    private var datasetRowCount = 0
    private var checkTimer: Timer?
    private var dashboardRefreshTimer: Timer?
    /// The body (camera body pose, ~3 a second): stretches, standing, walking,
    /// and the built-in classifier's "phone" confidence.
    private var bodyMotionAnalyzer = TrollBodyMotionAnalyzer()
    private var latestBodyReading: TrollBodyReading?
    private var latestPhoneConfidence: (confidence: Double, date: Date)?
    private var lastPhoneSeenDate: Date?
    private var lastStretchNoticeDate: Date?
    private static let minutesBetweenStretchNotices: TimeInterval = 20
    /// Zoned out (recorded only, never acted on).
    private var zoneOutDetector = TrollZoneOutDetector()
    private var lastFrontWindowKeyForZoneOut: String?
    /// Today's counts and the days grid are read from files — every few
    /// minutes while the window is open, not every second.
    private var lastDashboardHistoryRefreshDate = Date.distantPast
    private static let dashboardHistoryRefreshSeconds: TimeInterval = 5 * 60
    private var lastDashboardEyeRefreshUptime: TimeInterval = 0
    private var isReminderInProgress = false
    private var leftOffNoteForWelcomeBack: String?
    private var lastLoggedSittingMinutes = -1
    private var latestFocusScores = TrollCareDashboardModel.FocusScores.empty
    private var focusTimeline: [TrollCareDashboardModel.FocusPoint] = []
    private var careLog: [TrollCareDashboardModel.CareLogLine] = []
    private var careHistory: [TrollCareHistoryEntry] = []
    private var learnedLimitNote: String?
    private var scenarioTally = TrollCareScenarioTally()
    private var scenarioNoticeClearTask: Task<Void, Never>?
    // Patterns (TrollCarePatterns.swift): when to speak, typing, meals.
    private var deepFocusDetector = TrollDeepFocusDetector()
    private var isInDeepFocusNow = false
    private var typingFatigueAnalyzer = TrollTypingFatigueAnalyzer()
    private var lastTypingHabitSaveDate = Date.distantPast
    private var mealTracker = TrollMealTracker()
    private var lastFrontApplicationName: String?
    private var didUserComeBackSinceLastCheck = false
    private var wasHoldingForFocus = false
    private var lastBreakPraiseDate: Date?
    /// Keys and Delete presses since the last call (numbers only), from the
    /// global key monitor. nil = typing is not counted.
    var takeTypingCounts: (() -> (keystrokes: Int, corrections: Int))?
    // Behaviour (TrollBehaviourPatterns.swift): windows, stuck, day rhythm, sounds.
    static let soundsEnabledDefaultsKey = "trollCareSoundsEnabled"
    @Published private(set) var isSoundListeningEnabled: Bool
    private var soundTimeline = TrollSoundTimeline(secondsPerMoment: TrollSoundListener.secondsPerResult)
    private(set) var latestSoundSignals = TrollSoundSignals.silent
    private var lastLoggedSoundKind: TrollSoundKind?
    private var latestWindowSwitching = TrollWindowSwitching.none
    private var latestStuckDegree: Double = 0
    private var dayRhythm = TrollDayRhythm()
    private var lastDayRhythmSaveDate = Date.distantPast
    private var lastSnoringSignDate = Date.distantPast
    /// What the user said before leaving ("I'm going to eat").
    private var declaredActivityBeforeLeaving: (activity: TrollCareActivity, date: Date)?
    /// "I'm in a meeting / on a call": Troll stays quiet until then.
    private var quietBecauseTheUserSaidUntil: Date?
    static var dayRhythmFileURL: URL {
        TrollDailyMemory.memoryDirectoryURL.appendingPathComponent("care-day-rhythm.json")
    }
    /// Filled by CompanionManager: a conversation with Troll is going on.
    var isTalkingWithTroll: () -> Bool = { false }
    /// Filled by CompanionManager: the user's voice was heard in the last seconds.
    var isUserSpeakingRecently: () -> Bool = { false }
    /// The user said yes to "want me to help?": Troll looks at the screen (action mode).
    var offerHelpWithTheScreen: (() -> Void)?
    // Side bar at the screen edge (UI/TrollEdgeBarView.swift): the key points, always in view.
    static let edgeBarEnabledDefaultsKey = "trollCareEdgeBarEnabled"
    let edgeBarModel = TrollEdgeBarModel()
    @Published private(set) var isEdgeBarEnabled: Bool
    // Self-review (TrollCareSelfReview.swift): once a day Troll looks at how it cared.
    static let selfReviewEnabledDefaultsKey = "trollCareSelfReviewEnabled"
    static var careLessonsFileURL: URL {
        TrollDailyMemory.memoryDirectoryURL.appendingPathComponent("care-lessons.json")
    }
    @Published private(set) var isSelfReviewEnabled: Bool
    private var careLessons = TrollCareLessons()
    private var isSelfReviewRunning = false
    private var lastSelfReviewCheckDate = Date.distantPast
    private var selfReviewAttemptsThisLaunch = 0
    static var typingHabitFileURL: URL {
        TrollDailyMemory.memoryDirectoryURL.appendingPathComponent("care-typing-habit.json")
    }
    static var mealHabitFileURL: URL {
        TrollDailyMemory.memoryDirectoryURL.appendingPathComponent("care-meals.json")
    }

    private init() {
        let userDefaults = UserDefaults.standard
        areRemindersEnabled = userDefaults.object(forKey: Self.remindersEnabledDefaultsKey) as? Bool ?? true
        isCameraEnabled = userDefaults.bool(forKey: Self.cameraEnabledDefaultsKey)
        isSelfReviewEnabled = userDefaults.object(forKey: Self.selfReviewEnabledDefaultsKey) as? Bool ?? true
        isEdgeBarEnabled = userDefaults.object(forKey: Self.edgeBarEnabledDefaultsKey) as? Bool ?? true
        isSoundListeningEnabled = userDefaults.bool(forKey: Self.soundsEnabledDefaultsKey)
        var wellbeingSettings = TrollWellbeingSettings()
        let savedSittingLimitMinutes = userDefaults.integer(forKey: Self.sittingLimitMinutesDefaultsKey)
        if savedSittingLimitMinutes >= 5 {
            wellbeingSettings.sittingLimitMinutes = savedSittingLimitMinutes
        }
        let disabledScenarioNames = userDefaults.stringArray(forKey: Self.disabledScenariosDefaultsKey) ?? []
        wellbeingSettings.disabledScenarios = Set(disabledScenarioNames.compactMap(TrollCareScenario.init(rawValue:)))
        wellbeingCoach = TrollWellbeingCoach(settings: wellbeingSettings)
    }

    func start() {
        guard checkTimer == nil else { return }
        careHistory = Self.loadCareHistory()
        scenarioTally = Self.loadScenarioTally()
        typingFatigueAnalyzer = Self.loadHabit(TrollTypingFatigueAnalyzer.self, from: Self.typingHabitFileURL) ?? TrollTypingFatigueAnalyzer()
        mealTracker = Self.loadHabit(TrollMealTracker.self, from: Self.mealHabitFileURL) ?? TrollMealTracker()
        careLessons = Self.loadHabit(TrollCareLessons.self, from: Self.careLessonsFileURL) ?? TrollCareLessons()
        dayRhythm = Self.loadHabit(TrollDayRhythm.self, from: Self.dayRhythmFileURL) ?? TrollDayRhythm()
        TrollSoundListener.shared.setSoundKindHandler { [weak self] heardKind, heardDate in
            // Delivered on the main thread by the listener.
            MainActor.assumeIsolated {
                guard let self, let heardKind else { return }
                self.soundTimeline.record(heardKind, at: heardDate)
            }
        }
        TrollSoundListener.shared.isEnabled = isSoundListeningEnabled && areRemindersEnabled
        careLessons.applyLearnedValues(to: &wellbeingCoach.settings)
        datasetRowCount = Self.countDatasetRows()
        applyLearnedSittingLimitIfAny(now: Date())
        presenceCamera.onFaceReading = { [weak self] faceReading in
            Task { @MainActor in
                self?.handleFaceReading(faceReading)
            }
        }
        presenceCamera.onBodyReading = { [weak self] bodyReading in
            Task { @MainActor in
                self?.handleBodyReading(bodyReading)
            }
        }
        checkTimer = Timer.scheduledTimer(withTimeInterval: Self.secondsBetweenChecks, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.runCheck()
            }
        }
        print("🧍 Wellbeing: break reminders \(areRemindersEnabled ? "on, every \(wellbeingCoach.settings.sittingLimitMinutes) min" : "off"), tiredness camera \(isCameraEnabled ? "on" : "off"), \(careHistory.count) earlier answers, dataset \(datasetRowCount) rows")
        logCareEvent(tag: .started, symbolName: "heart.fill", text: "Troll Care started — break every \(wellbeingCoach.settings.sittingLimitMinutes) min")
        runCheck()
    }

    func setRemindersEnabled(_ shouldRemind: Bool) {
        areRemindersEnabled = shouldRemind
        TrollSoundListener.shared.isEnabled = shouldRemind && isSoundListeningEnabled
        UserDefaults.standard.set(shouldRemind, forKey: Self.remindersEnabledDefaultsKey)
        print("🧍 Wellbeing: break reminders \(shouldRemind ? "on" : "off")")
        logCareEvent(tag: .settingChanged, symbolName: "figure.stand", text: "Break reminders \(shouldRemind ? "on" : "off")")
        runCheck()
    }

    func setCameraEnabled(_ shouldUseCamera: Bool) {
        isCameraEnabled = shouldUseCamera
        cameraProblemText = nil
        UserDefaults.standard.set(shouldUseCamera, forKey: Self.cameraEnabledDefaultsKey)
        print("🧍 Wellbeing: tiredness camera \(shouldUseCamera ? "on" : "off")")
        runCheck()
    }

    /// The user's own choice (Troll Care window); learning stops changing it.
    func setSittingLimitMinutes(_ sittingLimitMinutes: Int) {
        let clampedMinutes = max(5, min(120, sittingLimitMinutes))
        wellbeingCoach.settings.sittingLimitMinutes = clampedMinutes
        UserDefaults.standard.set(clampedMinutes, forKey: Self.sittingLimitMinutesDefaultsKey)
        UserDefaults.standard.set(true, forKey: Self.sittingLimitSetByUserDefaultsKey)
        learnedLimitNote = nil
        print("🧍 Wellbeing: break every \(clampedMinutes) min (set by the user)")
        logCareEvent(tag: .settingChanged, symbolName: "slider.horizontal.3", text: "You set breaks every \(clampedMinutes) min")
        refreshPanelStatus(at: Date())
        refreshDashboard(now: Date())
    }

    func setCareVoice(_ careVoice: TrollCareVoice) {
        UserDefaults.standard.set(careVoice.rawValue, forKey: Self.careVoiceDefaultsKey)
        print("🧍 Wellbeing: care voice → \(careVoice.rawValue)")
        logCareEvent(tag: .settingChanged, symbolName: "speaker.wave.2.fill", text: "Troll Care voice: \(careVoice == .gemini ? "Gemini" : "Fish Audio")")
        refreshDashboard(now: Date())
    }

    /// For Siri's "Pause / Resume Troll break reminders" (Siri/TrollCareIntents.swift).
    var isBreakReminderPaused: Bool { wellbeingCoach.isSittingReminderPaused }

    /// "Hey Siri, how am I doing in Troll?": the panel's status line plus
    /// today's counts from today's care log file (so it survives a restart).
    func shortSummaryForSiri(now: Date = Date()) -> String {
        let todayCareLogText = (try? String(contentsOf: Self.careLogFileURL(for: now), encoding: .utf8)) ?? ""
        let todayCareLogLines = todayCareLogText.split(separator: "\n").map(String.init)
        return TrollCareSiriSummary.sentence(
            isTrollCareOn: areRemindersEnabled,
            statusText: panelStatusText,
            isBreakReminderPaused: wellbeingCoach.isSittingReminderPaused,
            todayCounts: TrollCareDailyRecap.counts(fromLogLines: todayCareLogLines)
        )
    }

    /// The pause button on the HUD's break timer: sitting reminders stop,
    /// tired / phone / night checks continue.
    func setBreakReminderPaused(_ isPaused: Bool) {
        wellbeingCoach.isSittingReminderPaused = isPaused
        print("🧍 Wellbeing: break reminder \(isPaused ? "paused" : "resumed")")
        logCareEvent(tag: .settingChanged, symbolName: isPaused ? "pause.circle.fill" : "play.circle.fill", text: isPaused ? "Break reminder paused" : "Break reminder resumed")
        refreshEdgeBar(now: Date(), isScreenLocked: false)
        refreshPanelStatus(at: Date())
        refreshDashboard(now: Date())
    }

    /// "Listen to sounds" in the Troll Care window: sound TYPES only, on this Mac.
    func setSoundListeningEnabled(_ shouldListen: Bool) {
        isSoundListeningEnabled = shouldListen
        UserDefaults.standard.set(shouldListen, forKey: Self.soundsEnabledDefaultsKey)
        TrollSoundListener.shared.isEnabled = shouldListen && areRemindersEnabled
        if !shouldListen { soundTimeline = TrollSoundTimeline(secondsPerMoment: TrollSoundListener.secondsPerResult) }
        print("👂 Wellbeing: sound types \(shouldListen ? "on" : "off")")
        logCareEvent(tag: .settingChanged, symbolName: shouldListen ? "ear" : "ear.trianglebadge.exclamationmark", text: "Listening to sound types \(shouldListen ? "on" : "off")")
        refreshDashboard(now: Date())
    }

    /// The user corrected Troll or said what they are doing (care_feedback,
    /// from the voice model or the agent). Troll believes it and learns.
    /// Returns what changed, for the model to tell the user.
    func applyCareFeedback(correction correctionName: String, activity activityName: String, timing timingName: String, note: String, now: Date = Date()) -> String {
        let careCorrection = TrollCareCorrection(rawValue: correctionName) ?? .none
        let careActivity = TrollCareActivity(rawValue: activityName) ?? .none
        let activityTiming = TrollCareActivityTiming(rawValue: timingName)
        var whatChanged: [String] = []
        switch careCorrection {
        case .notSleeping, .onPhone:
            let awakeOpenness = attentionAnalyzer.learnFromAwakeCorrection(at: now)
            wellbeingCoach.forgetTiredSigns(at: now)
            if let awakeOpenness {
                whatChanged.append(String(format: "the eye readings of the last two minutes (down to %.2f) now count as awake eyes", awakeOpenness))
            }
            whatChanged.append("the tired signs were dropped and no tired question comes for \(wellbeingCoach.settings.minutesQuietAfterTiredNo) minutes")
        case .notTired:
            wellbeingCoach.forgetTiredSigns(at: now)
            whatChanged.append("no tired question for \(wellbeingCoach.settings.minutesQuietAfterTiredNo) minutes")
        case .notDistracted:
            wellbeingCoach.muteDistractionChecks(at: now)
            whatChanged.append("no distraction question for \(wellbeingCoach.settings.minutesQuietAfterDistractionNo) minutes")
        case .workingOffScreen:
            wellbeingCoach.muteAwayFromScreenChecks(at: now)
            whatChanged.append("looking away with still hands counts as work for the next hour")
        case .none:
            break
        }
        switch (careActivity, activityTiming) {
        case (.none, _):
            break
        case (_, .leavingNow?):
            declaredActivityBeforeLeaving = (careActivity, now)
            whatChanged.append("Troll will greet them back without asking")
        case (.meal, _):
            // Eating now at the desk, or just back from a meal.
            if let countedMeal = mealTracker.recordMealEatenAtTheDesk(at: now) {
                whatChanged.append("\(countedMeal.name(replyInIndonesian: false)) is counted for today")
            } else {
                whatChanged.append("the meal is counted")
            }
            Self.saveHabit(mealTracker, to: Self.mealHabitFileURL)
        case (.meeting, _), (.call, _):
            quietBecauseTheUserSaidUntil = now.addingTimeInterval(Double(TrollCareFeedback.quietMinutesForMeetingOrCall) * 60)
            whatChanged.append("Troll stays quiet for \(TrollCareFeedback.quietMinutesForMeetingOrCall) minutes (except if they fall asleep)")
        default:
            break
        }
        let timeText = now.formatted(date: .omitted, time: .shortened)
        if let lessonText = TrollCareFeedback.lessonText(correction: careCorrection, activity: careActivity, timing: activityTiming, note: note, timeText: timeText) {
            careLessons.recordUserFeedback(lessonText, at: now)
            Self.saveHabit(careLessons, to: Self.careLessonsFileURL)
            print("🙋 Wellbeing: \(lessonText)")
            logCareEvent(tag: .corrected, symbolName: "hand.raised", text: lessonText, values: [("correction", careCorrection.rawValue), ("activity", careActivity.rawValue), ("timing", activityTiming?.rawValue ?? "none")])
            appendDatasetRow(rowKind: "feedback", signKind: [careCorrection.rawValue, careActivity.rawValue].filter { $0 != "none" }.joined(separator: "+"), at: now)
        }
        refreshDashboard(now: now)
        guard !whatChanged.isEmpty else { return "Noted — nothing to change in Troll Care." }
        return "Noted: " + whatChanged.joined(separator: "; ") + "."
    }

    /// The room changed (talking, singing, eating…): one log line per change,
    /// so the care log reads like a story of the day (sound types only).
    private func logSoundChangeIfAny(now: Date) {
        let currentKind = latestSoundSignals.currentKind
        guard currentKind != lastLoggedSoundKind else { return }
        lastLoggedSoundKind = currentKind
        guard let currentKind, currentKind != .typing else { return }
        logCareEvent(tag: .heard, symbolName: currentKind.systemIconName, text: "Heard: \(currentKind.title.lowercased())", values: [("sound", currentKind.rawValue)])
    }

    /// "Side bar" in the Troll Care window.
    func setEdgeBarEnabled(_ shouldShowEdgeBar: Bool) {
        isEdgeBarEnabled = shouldShowEdgeBar
        UserDefaults.standard.set(shouldShowEdgeBar, forKey: Self.edgeBarEnabledDefaultsKey)
        print("🧍 Wellbeing: side bar \(shouldShowEdgeBar ? "on" : "off")")
        refreshEdgeBar(now: Date(), isScreenLocked: Self.isScreenLocked())
        refreshDashboard(now: Date())
    }

    /// "+5 min" / "+15 min" on the side bar's break card.
    func postponeBreakQuestion(byMinutes minutes: Int) {
        wellbeingCoach.postponeBreakQuestion(byMinutes: minutes, at: Date())
        print("🧍 Wellbeing: break question moved by \(minutes) min (side bar)")
        logCareEvent(tag: .settingChanged, symbolName: "clock.arrow.circlepath", text: "You moved the break question by \(minutes) min", values: [("minutes", "\(minutes)")])
        refreshPanelStatus(at: Date())
        refreshEdgeBar(now: Date(), isScreenLocked: false)
        refreshDashboard(now: Date())
    }

    /// The side bar's three rings, from the same numbers as everything else.
    private func refreshEdgeBar(now: Date, isScreenLocked: Bool) {
        edgeBarModel.isVisible = TrollEdgeBarVisibility.isVisible(
            isTrollCareOn: areRemindersEnabled,
            isSideBarSwitchedOn: isEdgeBarEnabled,
            isScreenLocked: isScreenLocked,
            isTrollCareWindowInView: isDashboardOpen && !isCareWindowMinimised
        )
        guard edgeBarModel.isVisible else { return }
        edgeBarModel.careStateTitle = careStateTracker.state.title
        edgeBarModel.careStateIconName = careStateTracker.state.systemIconName
        edgeBarModel.nextBreakReminderDate = wellbeingCoach.nextSittingReminderDate()
        edgeBarModel.isBreakReminderPaused = wellbeingCoach.isSittingReminderPaused
        edgeBarModel.keyPoints = [
            TrollKeyPoints.focus(
                combinedScore: latestFocusScores.combinedScore,
                cameraScore: latestFocusScores.cameraScore,
                keyboardScore: latestFocusScores.keyboardScore,
                mouseScore: latestFocusScores.mouseScore,
                windowScore: latestFocusScores.windowScore,
                careStateTitle: careStateTracker.state.title
            ),
            TrollKeyPoints.breakTimer(
                sittingSeconds: wellbeingCoach.sittingSeconds(at: now),
                sittingLimitMinutes: wellbeingCoach.settings.sittingLimitMinutes,
                nextBreakReminderDate: wellbeingCoach.nextSittingReminderDate(),
                isPaused: wellbeingCoach.isSittingReminderPaused,
                now: now
            ),
            TrollKeyPoints.eyeRest(
                screenGazeMinutes: wellbeingCoach.screenGazeMinutes(at: now),
                eyeRestMinutes: wellbeingCoach.settings.eyeRestMinutes,
                isWatching: isCameraRunning && wellbeingCoach.isEnabled(.eyeRest)
            )
        ]
    }

    /// "Learn from my reactions" in the Troll Care window.
    func setSelfReviewEnabled(_ shouldReviewItself: Bool) {
        isSelfReviewEnabled = shouldReviewItself
        UserDefaults.standard.set(shouldReviewItself, forKey: Self.selfReviewEnabledDefaultsKey)
        print("🧠 Care self-review \(shouldReviewItself ? "on" : "off")")
        logCareEvent(tag: .settingChanged, symbolName: "brain.head.profile", text: "Learning from your reactions switched \(shouldReviewItself ? "on" : "off")")
        refreshDashboard(now: Date())
    }

    /// The "Forget" button: every lesson gone, every setting Troll moved back
    /// to how it ships.
    func forgetCareLessons() {
        careLessons.forgetEverything(settings: &wellbeingCoach.settings)
        Self.saveHabit(careLessons, to: Self.careLessonsFileURL)
        print("🧠 Care self-review: everything learned was forgotten")
        logCareEvent(tag: .settingChanged, symbolName: "arrow.uturn.backward", text: "You made Troll forget what it learned about caring for you")
        refreshPanelStatus(at: Date())
        refreshDashboard(now: Date())
    }

    /// Once a day: a language model reads yesterday's care log — numbers
    /// only — and Troll keeps what it learned (fenced, see TrollCareLessons).
    /// Needs a cloud model; on the Local brain nothing leaves the Mac, so no review.
    private func runSelfReviewIfDue(now: Date) {
        guard isSelfReviewEnabled, areRemindersEnabled, !isSelfReviewRunning, selfReviewAttemptsThisLaunch < 3,
              now.timeIntervalSince(lastSelfReviewCheckDate) >= 10 * 60 else { return }
        lastSelfReviewCheckDate = now
        guard careWriterEndpoint() != nil,
              let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) else { return }
        let yesterdayKey = TrollCareScenarioTally.dayKey(for: yesterday)
        let yesterdayLogText = (try? String(contentsOf: Self.careLogFileURL(for: yesterday), encoding: .utf8)) ?? ""
        let yesterdayLogLines = yesterdayLogText.split(separator: "\n").map(String.init)
        let reviewableLines = TrollCareSelfReview.reviewableLines(fromLogLines: yesterdayLogLines)
        guard TrollCareSelfReview.shouldReview(dayKey: yesterdayKey, lessons: careLessons, reviewableLineCount: reviewableLines.count) else { return }

        isSelfReviewRunning = true
        selfReviewAttemptsThisLaunch += 1
        let reviewMessage = TrollCareSelfReview.userMessage(
            dayKey: yesterdayKey,
            reviewableLines: reviewableLines,
            counts: TrollCareDailyRecap.counts(fromLogLines: yesterdayLogLines),
            deskMinutes: nil,
            settings: wellbeingCoach.settings,
            lessons: careLessons
        )
        print("🧠 Care self-review: reading \(reviewableLines.count) lines of \(yesterdayKey) (numbers only)")
        Task { @MainActor in
            defer { self.isSelfReviewRunning = false }
            // No answer (offline, model error): try again later, at most 3 times per launch.
            guard let modelReply = await self.writeWithCareModel(
                systemPrompt: TrollCareSelfReview.systemPrompt,
                userMessage: reviewMessage,
                maximumOutputTokens: 500,
                returnsRawText: true
            ) else { return }
            // An answer, readable or not, settles this day.
            self.careLessons.markReviewed(dayKey: yesterdayKey)
            guard let careReview = TrollCareSelfReview.parse(modelReply: modelReply) else {
                print("🧠 Care self-review: the answer was not readable — nothing learned from \(yesterdayKey)")
                Self.saveHabit(self.careLessons, to: Self.careLessonsFileURL)
                return
            }
            let lessonCountBefore = self.careLessons.lessons.count
            let appliedAdjustments = self.careLessons.take(careReview, settings: &self.wellbeingCoach.settings, at: Date())
            Self.saveHabit(self.careLessons, to: Self.careLessonsFileURL)
            for newLesson in self.careLessons.lessons.suffix(max(0, self.careLessons.lessons.count - lessonCountBefore)) {
                print("🧠 Care self-review lesson: \(newLesson.text)")
                self.logCareEvent(tag: .learned, symbolName: "sparkles", text: "Learned: \(newLesson.text)")
            }
            for appliedAdjustment in appliedAdjustments {
                let adjustmentText = TrollCareSelfReview.describe(appliedAdjustment)
                print("🧠 Care self-review change: \(adjustmentText)")
                self.logCareEvent(tag: .learned, symbolName: "slider.horizontal.3", text: "Changed: \(adjustmentText)", values: [("setting", appliedAdjustment.settingName), ("from", "\(Int(appliedAdjustment.fromValue))"), ("to", "\(Int(appliedAdjustment.toValue))")])
            }
            if careReview.lessons.isEmpty && appliedAdjustments.isEmpty {
                print("🧠 Care self-review: nothing clear enough to learn from \(yesterdayKey)")
            }
            self.refreshDashboard(now: Date())
        }
    }

    /// Put into the voice model's instruction when a conversation starts, so
    /// it knows how the user is doing without having to ask its tool first.
    func careSnapshotForConversationStart(now: Date = Date()) -> String? {
        guard areRemindersEnabled else { return nil }
        var snapshotParts = [liveStatusForVoiceModel(now: now)]
        if let careLessonsText {
            snapshotParts.append("What Troll learned about caring for this user:\n" + careLessonsText)
        }
        return snapshotParts.joined(separator: "\n")
    }

    /// For prompts and reports: the lessons Troll keeps, newest last.
    private var careLessonsText: String? {
        guard !careLessons.lessons.isEmpty else { return nil }
        return careLessons.lessons.suffix(5).map { "- \($0.text)" }.joined(separator: "\n")
    }

    /// A switch in the Troll Care window's scenario list.
    func setScenarioEnabled(_ careScenario: TrollCareScenario, _ isEnabled: Bool) {
        if isEnabled {
            wellbeingCoach.settings.disabledScenarios.remove(careScenario)
        } else {
            wellbeingCoach.settings.disabledScenarios.insert(careScenario)
        }
        UserDefaults.standard.set(wellbeingCoach.settings.disabledScenarios.map(\.rawValue).sorted(), forKey: Self.disabledScenariosDefaultsKey)
        print("🧍 Wellbeing: scenario \(careScenario.rawValue) \(isEnabled ? "on" : "off")")
        logCareEvent(tag: .settingChanged, symbolName: careScenario.systemIconName, text: "Scenario “\(careScenario.title)” switched \(isEnabled ? "on" : "off")")
        refreshPanelStatus(at: Date())
        refreshDashboard(now: Date())
    }

    /// The "Try" button of a scenario: Troll says and asks exactly what it
    /// would in the real situation, with example numbers. Nothing is
    /// recorded, learned from or started (no nap, no dataset row).
    func rehearseScenario(_ careScenario: TrollCareScenario) {
        guard areRemindersEnabled, !isReminderInProgress, isTrollFreeToTalk() else {
            print("🧍 Rehearsal (\(careScenario.rawValue)) not started: Troll is busy or Troll Care is off")
            showScenarioNotice(areRemindersEnabled ? "Troll is busy right now — try again in a moment." : "Turn on break reminders first.")
            return
        }
        let shouldReplyInIndonesian = replyInIndonesian()
        let napMinutes = Self.napMinutes
        let closingSentence = TrollCareMessageWriter.rehearsalClosingSentence(replyInIndonesian: shouldReplyInIndonesian)
        print("🧍 Rehearsal: \(careScenario.rawValue)")
        showScenarioNotice("Trying “\(careScenario.title)” — nothing is recorded.")
        isReminderInProgress = true
        Task { @MainActor in
            defer { self.isReminderInProgress = false }
            switch TrollCareRehearsal.rehearsal(for: careScenario, settings: self.wellbeingCoach.settings) {
            case .question(let careReason):
                let spokenReminder = TrollCareMessageWriter.fallbackSpokenReminder(for: careReason, replyInIndonesian: shouldReplyInIndonesian, napMinutes: napMinutes)
                self.logCareEvent(tag: .rehearsal, symbolName: careScenario.systemIconName, text: "Rehearsal — asked: \(spokenReminder)")
                guard let askUserYesNo = self.askUserYesNo else { return }
                if case .dozingOff = careReason {
                    NSSound(named: "Hero")?.play()
                    try? await Task.sleep(nanoseconds: 700_000_000)
                }
                let isFellAsleepRehearsal: Bool
                if case .dozingOff = careReason { isFellAsleepRehearsal = true } else { isFellAsleepRehearsal = false }
                let rehearsalMessage = TrollCareMessage(
                    kind: isFellAsleepRehearsal ? .warn : .ask,
                    sentence: spokenReminder,
                    facts: "This is a rehearsal the user started with the Try button — nothing was really measured. In the real situation: " + TrollCareMessageWriter.reasonDescription(careReason)
                )
                let careAnswer = await askUserYesNo(rehearsalMessage, TrollCareMessageWriter.pillQuestion(for: careReason, replyInIndonesian: shouldReplyInIndonesian))
                print("🧍 Rehearsal answer: \(careAnswer.rawValue)")
                self.logCareEvent(tag: .rehearsal, symbolName: "checkmark.circle", text: "Rehearsal — you answered: \(careAnswer == .yes ? "yes" : careAnswer == .no ? "no" : "nothing")")
                self.sayToUser(closingSentence)
            case .nudge(let careNudge):
                let nudgeSentence = TrollCareMessageWriter.nudgeSentence(for: careNudge, replyInIndonesian: shouldReplyInIndonesian, settings: self.wellbeingCoach.settings)
                self.logCareEvent(tag: .rehearsal, symbolName: careScenario.systemIconName, text: "Rehearsal — said: \(nudgeSentence)")
                self.showPillNotice?(TrollCareMessageWriter.pillNotice(for: careNudge, replyInIndonesian: shouldReplyInIndonesian, settings: self.wellbeingCoach.settings))
                self.sayToUser(nudgeSentence + " " + closingSentence)
            case .greeting(let awaySeconds):
                let welcomeBackSentence = TrollCareMessageWriter.welcomeBackAfterSteppingAwaySentence(awaySeconds: awaySeconds, leftOffNote: nil, replyInIndonesian: shouldReplyInIndonesian)
                self.logCareEvent(tag: .rehearsal, symbolName: careScenario.systemIconName, text: "Rehearsal — said: \(welcomeBackSentence)")
                self.showPillNotice?(TrollCareMessageWriter.welcomeBackPillNotice(replyInIndonesian: shouldReplyInIndonesian))
                self.sayToUser(welcomeBackSentence + " " + closingSentence)
            }
        }
    }

    /// A short line under the scenario list (shown for a few seconds).
    private func showScenarioNotice(_ noticeText: String) {
        dashboardModel.scenarioNotice = noticeText
        scenarioNoticeClearTask?.cancel()
        scenarioNoticeClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.dashboardModel.scenarioNotice = nil
        }
    }

    func setNapMinutes(_ napMinutes: Int) {
        let clampedMinutes = max(1, min(30, napMinutes))
        UserDefaults.standard.set(clampedMinutes, forKey: Self.napMinutesDefaultsKey)
        logCareEvent(tag: .settingChanged, symbolName: "bed.double.fill", text: "Nap length set to \(clampedMinutes) min")
        refreshDashboard(now: Date())
    }

    /// The camera session, for the live preview in the Troll Care window.
    var cameraPreviewSession: AVCaptureSession { presenceCamera.previewCaptureSession }

    /// One line for the agent's situation snapshot, so "how long have I been
    /// sitting?" or "am I tired?" get a real answer.
    func statusForAgentContext(now: Date = Date()) -> String? {
        guard areRemindersEnabled else { return nil }
        var statusParts: [String] = []
        if wellbeingCoach.isOnBreak {
            statusParts.append("the user is away on a break")
        } else {
            statusParts.append("the user has been at the Mac for \(wellbeingCoach.sittingMinutes(at: now)) min without a break (break reminder at \(wellbeingCoach.settings.sittingLimitMinutes) min)")
        }
        statusParts.append("focus score \(latestFocusScores.combinedScore)/100 (TrackerMode formula: camera, keyboard, mouse, window)")
        if isCameraRunning {
            statusParts.append("eye closures over 3 s in the last 10 min: \(wellbeingCoach.drowsyEpisodeCount(at: now))")
        }
        return "WELLBEING (Troll's own sensors, on this Mac): " + statusParts.joined(separator: "; ") + ". For more, call care_status (detail now / today / rules)."
    }

    /// For the voice model's check_on_user tool ("can you see me?", "how long
    /// have I been sitting?", "do I look tired?"): what the sensors say right
    /// now. Numbers only — there is no picture to describe.
    func liveStatusForVoiceModel(now: Date = Date()) -> String {
        guard areRemindersEnabled else {
            return "Break reminders and the camera are switched off in Troll's panel, so Troll is not checking on the user at all right now."
        }
        var statusSentences: [String] = ["Troll reads the user as: \(careStateTracker.state.title) (for \(careStateTracker.minutesInState(at: now)) min)."]
        if let napEndDate = wellbeingCoach.napEndDate {
            statusSentences.append("The user is taking a nap Troll offered; Troll wakes them at \(napEndDate.formatted(date: .omitted, time: .shortened)).")
        } else if wellbeingCoach.isOnBreak {
            statusSentences.append("The user is on a break (away from the Mac).")
        } else {
            statusSentences.append("The user has been at the Mac for \(wellbeingCoach.sittingMinutes(at: now)) min without a break; Troll suggests a break at \(wellbeingCoach.settings.sittingLimitMinutes) min.")
        }
        let secondsSinceKeyboard = Int(Self.secondsSinceLastKeyboardInput())
        let secondsSinceMouse = Int(Self.secondsSinceLastMouseInput())
        statusSentences.append("Keyboard last used \(secondsSinceKeyboard) s ago, mouse \(secondsSinceMouse) s ago. Focus score \(latestFocusScores.combinedScore)/100 (keyboard \(latestFocusScores.keyboardScore), mouse \(latestFocusScores.mouseScore), window \(latestFocusScores.windowScore)\(latestFocusScores.cameraScore.map { ", camera \($0)" } ?? "")).")
        if isCameraRunning, let latestAttentionResult,
           now.timeIntervalSince(latestAttentionResult.date) <= Self.cameraReadingStaleAfterSeconds {
            if latestAttentionResult.isFaceVisible {
                statusSentences.append("Camera (analysed on this Mac into numbers, no picture): the user's face is in view now, eyes \(latestAttentionResult.areEyesOpen ? "open" : "closed"), head \(Self.headPoseDescription(latestAttentionResult.headPose)), about \(Int(latestAttentionResult.blinksPerMinute)) blinks per minute, eyes closed \(Int(latestAttentionResult.eyesClosedShareLastMinute * 100)) % of the last minute; in the last 10 min: \(wellbeingCoach.drowsyEpisodeCount(at: now)) eye closures over 3 s and \(wellbeingCoach.yawnCount(at: now)) yawns; head bowed without typing (phone?) \(wellbeingCoach.lookingDownEpisodeCount(at: now)) times in 15 min.")
            } else {
                statusSentences.append("Camera on, but no face is in view right now.")
            }
        } else if isCameraEnabled {
            statusSentences.append("The camera is switched on but has no fresh frame yet.")
        } else {
            statusSentences.append("The camera ('Notice tiredness' in Troll's panel) is off, so Troll cannot tell if the user is there or tired.")
        }
        let wellbeingAssessment = currentWellbeingAssessment(now: now)
        if wellbeingAssessment.postureLevel != .unknown || wellbeingAssessment.distanceLevel != .unknown || wellbeingAssessment.lightLevel != .unknown {
            statusSentences.append("Head posture: \(wellbeingAssessment.postureText). Distance from the screen (an estimate, about ±25 %): \(wellbeingAssessment.distanceText). Light: \(wellbeingAssessment.lightText).")
        }
        if isCameraRunning, wellbeingCoach.isEnabled(.eyeRest) {
            statusSentences.append("Eyes on the screen for \(wellbeingCoach.screenGazeMinutes(at: now)) min without a 20-second look away (Troll suggests an eye rest at \(wellbeingCoach.settings.eyeRestMinutes) min).")
        }
        let distractionWindowMinutes = wellbeingCoach.settings.distractionWindowMinutes
        let distractionSeconds = appTimeTracker
            .timeSpent(since: now.addingTimeInterval(-Double(distractionWindowMinutes) * 60), until: now)
            .filter { $0.distractionKeyword != nil }
            .reduce(0) { $0 + $1.seconds }
        statusSentences.append("Distraction windows (YouTube, social media…): \(Int(distractionSeconds / 60)) of the last \(distractionWindowMinutes) min.")
        // Behaviour patterns: windows, stuck, the room, the day's rhythm.
        let sessionText = latestWindowSwitching.sessionApplicationNames.sorted().joined(separator: " + ")
        statusSentences.append("Windows in the last 10 min: \(latestWindowSwitching.switches) switches between \(latestWindowSwitching.distinctPlaces) places\(sessionText.isEmpty ? "" : " (working session: \(sessionText))"), scattered \(String(format: "%.1f", latestWindowSwitching.scatteredDegree)) of 1, messaging apps opened \(latestWindowSwitching.messagingChecks)×, help look-ups \(latestWindowSwitching.helpVisits); stuck \(String(format: "%.1f", latestStuckDegree)) of 1.")
        if isSoundListeningEnabled {
            let heardNowText = latestSoundSignals.currentKind.map { $0.title.lowercased() } ?? "nothing clear"
            statusSentences.append("Sounds (types only, nothing recorded): now \(heardNowText); someone talking in the room: \(latestSoundSignals.isConversationInTheRoom ? "yes" : "no"); coughs/sneezes in 30 min: \(latestSoundSignals.coughsInHalfAnHour).")
        } else {
            statusSentences.append("Sounds: not listened to (switched off in Troll Care).")
        }
        if let usualStart = dayRhythm.usualFirstActiveMinute(now: now), let usualStop = dayRhythm.usualLastActiveMinute(now: now) {
            statusSentences.append("Day rhythm: usually starts at the Mac around \(TrollDayRhythm.clockText(minute: usualStart)) and stops around \(TrollDayRhythm.clockText(minute: usualStop)); late night counts from \(TrollDayRhythm.clockText(minute: wellbeingCoach.settings.lateNightStartMinute)).")
        }
        let countTexts = TrollCareScenario.allCases.compactMap { careScenario -> String? in
            let countToday = scenarioTally.count(for: careScenario, at: now)
            return countToday > 0 ? "\(careScenario.title) \(countToday)×" : nil
        }
        if !countTexts.isEmpty { statusSentences.append("Today so far: \(countTexts.joined(separator: ", ")).") }
        if let learnedLimitNote { statusSentences.append(learnedLimitNote) }
        statusSentences.append("(More: detail \"today\" = today's tagged care log; detail \"rules\" = how every number is measured and when Troll speaks.)")
        return statusSentences.joined(separator: " ")
    }

    /// The greeting's extra sentence, once after each camera start.
    func cameraSentenceForNextGreeting() -> String? {
        guard isCameraWatching, shouldMentionCameraInNextGreeting else { return nil }
        shouldMentionCameraInNextGreeting = false
        return "I'm keeping an eye on you — the camera is watching for tiredness."
    }

    static func durationText(seconds: Int) -> String {
        seconds < 60 ? "\(seconds) s" : "\(seconds / 60) min \(seconds % 60) s"
    }

    static func headPoseDescription(_ headPose: TrollHeadPose) -> String {
        switch headPose {
        case .forward: return "facing the screen"
        case .lookingDown: return "tilted down"
        case .lookingUp: return "tilted up"
        case .turnedAside: return "turned away"
        case .unknown: return "angle unknown"
        }
    }

    // MARK: - Every 5 seconds

    private func runCheck() {
        let now = Date()
        let isScreenLocked = Self.isScreenLocked()
        updateCameraRunning(isScreenLocked: isScreenLocked)
        guard areRemindersEnabled else {
            panelStatusText = ""
            cameraStatusText = ""
            refreshEdgeBar(now: now, isScreenLocked: isScreenLocked)
            refreshDashboard(now: now)
            return
        }

        let secondsSinceKeyboard = Self.secondsSinceLastKeyboardInput()
        let secondsSinceMouse = Self.secondsSinceLastMouseInput()
        let idleSeconds = min(secondsSinceKeyboard, secondsSinceMouse)
        var isFaceVisible: Bool?
        if isCameraRunning, let latestAttentionResult,
           now.timeIntervalSince(latestAttentionResult.date) <= Self.cameraReadingStaleAfterSeconds {
            isFaceVisible = latestAttentionResult.isFaceVisible
        }

        let frontmostWindow = Self.frontmostApplicationAndWindowTitle()
        let isUserAtTheMac = !isScreenLocked && (idleSeconds < 60 || isFaceVisible == true)
        if isUserAtTheMac, let frontmostWindow, frontmostWindow.bundleIdentifier != Bundle.main.bundleIdentifier {
            appTimeTracker.record(applicationName: frontmostWindow.applicationName, windowTitle: frontmostWindow.windowTitle, at: now)
        }
        let isMeetingInFront = frontmostWindow.map {
            TrollMeetingDetector.looksLikeMeeting(bundleIdentifier: $0.bundleIdentifier, windowTitle: $0.windowTitle)
        } ?? false

        // TrackerMode's focus score: camera, mouse, keyboard and window.
        let distractionKeyword = frontmostWindow.flatMap {
            TrollDistractionClassifier.matchedDistractionKeyword(applicationName: $0.applicationName, windowTitle: $0.windowTitle)
        }
        let cameraScore = isFaceVisible == nil ? nil : attentionAnalyzer.smoothedAttentionScore
        let mouseScore = TrollActivityScores.mouseScore(secondsSinceMouseInput: secondsSinceMouse)
        let keyboardScore = TrollActivityScores.keyboardScore(secondsSinceKeyboardInput: secondsSinceKeyboard)
        let windowScore = TrollActivityScores.windowScore(distractionKeyword: distractionKeyword)
        latestFocusScores = TrollCareDashboardModel.FocusScores(
            combinedScore: TrollActivityScores.combinedFocusScore(cameraScore: cameraScore, mouseScore: mouseScore, keyboardScore: keyboardScore, windowScore: windowScore),
            cameraScore: cameraScore,
            mouseScore: mouseScore,
            keyboardScore: keyboardScore,
            windowScore: windowScore
        )
        if isUserAtTheMac {
            focusTimeline.append(TrollCareDashboardModel.FocusPoint(
                date: now,
                combinedScore: latestFocusScores.combinedScore,
                cameraScore: cameraScore,
                inputActivityScore: (keyboardScore + mouseScore) / 2
            ))
            if focusTimeline.count > Self.maximumFocusTimelinePoints {
                focusTimeline.removeFirst(focusTimeline.count - Self.maximumFocusTimelinePoints)
            }
        }

        // The room (sound types only, when switched on): someone talking or a
        // phone ringing means Troll waits; snoring is the clearest sign of sleep;
        // chewing near a meal time is the meal, eaten at the desk.
        latestSoundSignals = isSoundListeningEnabled
            ? TrollSoundSignals.read(soundTimeline, now: now, isTalkingWithTroll: isTalkingWithTroll())
            : .silent
        logSoundChangeIfAny(now: now)
        if latestSoundSignals.isSnoring, idleSeconds >= 30, isFaceVisible != false,
           now.timeIntervalSince(lastSnoringSignDate) >= 5 * 60 {
            lastSnoringSignDate = now
            drowsinessLevelsSinceLastCheck.append(.microsleep)
            print("😴 Wellbeing: snoring heard with still hands → treated as falling asleep")
            logCareEvent(tag: .heard, symbolName: "zzz", text: "Snoring heard with still hands — treated as falling asleep", values: [("sound", TrollSoundKind.snoring.rawValue)])
        }
        if latestSoundSignals.isEating, let eatenMeal = mealTracker.recordMealEatenAtTheDesk(at: now) {
            Self.saveHabit(mealTracker, to: Self.mealHabitFileURL)
            logCareEvent(tag: .heard, symbolName: "fork.knife", text: "Eating at the desk — counted as \(eatenMeal.name(replyInIndonesian: false))", values: [("sound", TrollSoundKind.eating.rawValue)])
        }
        let isQuietBecauseTheUserSaid = quietBecauseTheUserSaidUntil.map { now < $0 } ?? false
        let isRoomBusy = latestSoundSignals.isConversationInTheRoom || latestSoundSignals.currentKind == .phoneRinging || isQuietBecauseTheUserSaid

        // How the user moves between windows, and whether they look stuck.
        latestWindowSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: appTimeTracker.visits, now: now)
        latestStuckDegree = TrollStuckEstimator.degree(
            switching: latestWindowSwitching,
            correctionRatio: typingFatigueAnalyzer.correctionRatio(at: now),
            isAtTheDesk: isUserAtTheMac
        )

        // The day's rhythm: late night follows the user's own stopping time.
        if isUserAtTheMac {
            dayRhythm.recordActivity(at: now, seconds: Self.secondsBetweenChecks)
            if now.timeIntervalSince(lastDayRhythmSaveDate) >= 5 * 60 {
                lastDayRhythmSaveDate = now
                Self.saveHabit(dayRhythm, to: Self.dayRhythmFileURL)
            }
        }
        wellbeingCoach.settings.lateNightStartMinute = dayRhythm.lateNightStartMinute(now: now)

        // Zoned out (recorded only): eyes open to the screen, gaze and head
        // still, hands still, the same window, no video or meeting — a minute.
        let frontWindowKey = frontmostWindow.map { $0.applicationName + "\u{1F}" + $0.windowTitle }
        let didFrontWindowChangeForZoneOut = frontWindowKey != lastFrontWindowKeyForZoneOut
        lastFrontWindowKeyForZoneOut = frontWindowKey
        let isFaceTowardScreenWithOpenEyes = isFaceVisible == true
            && (latestAttentionResult.map { $0.areEyesOpen && $0.headPose != .lookingDown && $0.headPose != .turnedAside } ?? false)
        if let zoneOutEvent = zoneOutDetector.update(
            date: now,
            isFaceTowardScreen: isFaceTowardScreenWithOpenEyes,
            idleSeconds: idleSeconds,
            didFrontWindowChange: didFrontWindowChangeForZoneOut,
            isVideoOrMeetingInFront: isMeetingInFront || distractionKeyword != nil
        ) {
            switch zoneOutEvent {
            case .started:
                print("🌫️ Wellbeing: staring at the screen for a minute — recorded only")
            case .ended(let seconds):
                logCareEvent(tag: .zonedOut, symbolName: "cloud", text: "Staring for \(Int(seconds)) s — eyes on the screen, nothing moving (recorded only)", values: [("seconds", "\(Int(seconds))")])
                appendDatasetRow(rowKind: "sign", signKind: "zonedOut", signSeconds: seconds, at: now)
            }
        }

        // Standing (camera body pose) is not sitting: for the coach the user
        // is away from the desk while they stand, so a break can begin.
        var wellbeingSample = TrollWellbeingSample(
            date: now,
            secondsSinceLastKeyboardOrMouseInput: idleSeconds,
            isScreenLocked: isScreenLocked,
            isFaceVisible: isStandingNow(at: now) ? false : isFaceVisible,
            newDrowsinessLevels: drowsinessLevelsSinceLastCheck,
            canInterruptNow: !isReminderInProgress && !isMeetingInFront && !isRoomBusy && isTrollFreeToTalk()
        )
        wellbeingSample.isPhoneSeenRecently = lastPhoneSeenDate.map { now.timeIntervalSince($0) <= TrollPhoneEvidence.secondsPhoneSeenStaysRecent } ?? false
        wellbeingSample.scatteredDegree = latestWindowSwitching.scatteredDegree
        wellbeingSample.switchesInTenMinutes = latestWindowSwitching.switches
        wellbeingSample.placesInTenMinutes = latestWindowSwitching.distinctPlaces
        wellbeingSample.stuckDegree = latestStuckDegree
        wellbeingSample.coughsInHalfAnHour = latestSoundSignals.coughsInHalfAnHour
        if isFaceVisible == true, let currentHeadPose = latestAttentionResult?.headPose {
            wellbeingSample.isLookingAwayFromScreen = currentHeadPose == .lookingDown || currentHeadPose == .turnedAside
        }
        wellbeingSample.newYawns = yawnsSinceLastCheck
        wellbeingSample.canInterruptForUrgentCheck = !isReminderInProgress && !isMeetingInFront && isTrollFreeForUrgentCheck()
        if isFaceVisible == true, let latestAttentionResult {
            wellbeingSample.lookingDownSeconds = latestAttentionResult.lookingDownSeconds
        }
        // For the eye-rest, too-close, dim-light and distracted scenarios.
        if let isFaceVisible {
            wellbeingSample.isFacingScreen = isFaceVisible && latestAttentionResult?.headPose != .turnedAside
        }
        let wellbeingAssessment = currentWellbeingAssessment(now: now)
        wellbeingSample.isTooCloseToScreen = wellbeingAssessment.isTooClose
        wellbeingSample.isLightLow = wellbeingAssessment.isLightLow
        let distractionWindowSeconds = Double(wellbeingCoach.settings.distractionWindowMinutes) * 60
        wellbeingSample.distractionSecondsInWindow = appTimeTracker
            .timeSpent(since: now.addingTimeInterval(-distractionWindowSeconds), until: now)
            .filter { $0.distractionKeyword != nil }
            .reduce(0) { $0 + $1.seconds }
        wellbeingSample.distractionKeywordInFront = isUserAtTheMac ? distractionKeyword : nil

        // Patterns: deep focus and breakpoints decide WHEN something that can
        // wait is said; typing gives one more tired sign; meal time one question.
        let frontApplicationName = frontmostWindow?.applicationName
        let didFrontApplicationChange = frontApplicationName != lastFrontApplicationName
        lastFrontApplicationName = frontApplicationName
        isInDeepFocusNow = deepFocusDetector.update(
            date: now,
            frontApplicationName: isUserAtTheMac ? frontApplicationName : nil,
            idleSeconds: idleSeconds,
            isDistractionInFront: distractionKeyword != nil,
            sameSessionApplicationNames: latestWindowSwitching.sessionApplicationNames
        )
        wellbeingSample.isInDeepFocus = isInDeepFocusNow
        wellbeingSample.isTypingNow = TrollBreakpointDetector.isTypingNow(secondsSinceKeyboardInput: secondsSinceKeyboard)
        wellbeingSample.isAtBreakpoint = TrollBreakpointDetector.isBreakpoint(
            didFrontApplicationChange: didFrontApplicationChange,
            idleSeconds: idleSeconds,
            didUserJustComeBack: didUserComeBackSinceLastCheck
        )
        didUserComeBackSinceLastCheck = false
        if let typingCounts = takeTypingCounts?() {
            if typingFatigueAnalyzer.record(keystrokes: typingCounts.keystrokes, corrections: typingCounts.corrections, at: now) {
                wellbeingSample.newTypingFatigueSigns = 1
                let typingComparison = typingFatigueAnalyzer.comparison(at: now)
                let typingText = typingComparison.map {
                    "Typing slower with more corrections than usual: \(Int($0.recentKeystrokesPerMinute)) keys/min (usual \(Int($0.usualKeystrokesPerMinute))), corrections \(Int(($0.recentCorrectionShare * 100).rounded())) % (usual \(Int(($0.usualCorrectionShare * 100).rounded())) %)"
                } ?? "Typing slower with more corrections than usual"
                print("⌨️ Wellbeing: \(typingText)")
                logCareEvent(tag: .typingFatigue, symbolName: "keyboard", text: typingText)
                appendDatasetRow(rowKind: "sign", signKind: "typingFatigue", at: now)
            }
            if now.timeIntervalSince(lastTypingHabitSaveDate) >= 5 * 60 {
                lastTypingHabitSaveDate = now
                Self.saveHabit(typingFatigueAnalyzer, to: Self.typingHabitFileURL)
            }
        }
        wellbeingSample.dueMeal = mealTracker.dueMeal(now: now, sittingMinutes: wellbeingCoach.sittingMinutes(at: now))
        drowsinessLevelsSinceLastCheck = []
        yawnsSinceLastCheck = 0
        let lookingDownEpisodesBefore = wellbeingCoach.lookingDownEpisodeCount(at: now)
        let wellbeingEvents = wellbeingCoach.ingest(wellbeingSample)
        // One status that changes with what the user does (logged when it changes).
        let observedCareState = TrollCareState.derive(
            isWatching: areRemindersEnabled,
            isNapping: wellbeingCoach.isNapping,
            isOnBreak: wellbeingCoach.isOnBreak,
            hasSteppedAway: wellbeingCoach.steppedAwaySince != nil,
            tiredSignCount: wellbeingCoach.drowsyEpisodeCount(at: now) + wellbeingCoach.yawnCount(at: now),
            isDistractionInFront: isUserAtTheMac && (distractionKeyword != nil || latestWindowSwitching.scatteredDegree >= TrollWindowSwitchingAnalyzer.scatteredFromDegree),
            isInDeepFocus: isInDeepFocusNow,
            idleSeconds: idleSeconds,
            isConversationInTheRoom: latestSoundSignals.isConversationInTheRoom,
            isStuck: latestStuckDegree >= TrollStuckEstimator.stuckFromDegree,
            isFaceTowardScreen: isFaceVisible == true ? !wellbeingSample.isLookingAwayFromScreen : (isFaceVisible == false ? false : nil)
        )
        if let careStateChange = careStateTracker.update(observedCareState, at: now) {
            print("🧭 Wellbeing: \(careStateChange.from.title) → \(careStateChange.to.title)")
            logCareEvent(tag: .state, symbolName: careStateChange.to.systemIconName, text: "\(careStateChange.from.title) → \(careStateChange.to.title)", values: [("from", careStateChange.from.rawValue), ("to", careStateChange.to.rawValue)])
        }
        let isHoldingForFocus = wellbeingCoach.focusHoldSince != nil
        if isHoldingForFocus != wasHoldingForFocus {
            wasHoldingForFocus = isHoldingForFocus
            if isHoldingForFocus {
                print("⏳ Wellbeing: a reminder waits for a pause (\(isInDeepFocusNow ? "deep focus" : "typing"))")
                logCareEvent(tag: .held, symbolName: "hourglass", text: "A reminder is waiting for a pause — you are \(isInDeepFocusNow ? "in deep focus" : "typing")")
            }
        }
        if wellbeingCoach.lookingDownEpisodeCount(at: now) > lookingDownEpisodesBefore {
            print("📱 Wellbeing: head down \(Int(wellbeingSample.lookingDownSeconds))s without typing (\(wellbeingCoach.lookingDownEpisodeCount(at: now)) in 15 min)")
            logCareEvent(tag: .headDown, symbolName: "iphone", text: "Head down \(Int(wellbeingSample.lookingDownSeconds)) s without typing — phone? (\(wellbeingCoach.lookingDownEpisodeCount(at: now)) in 15 min)", values: [("seconds", "\(Int(wellbeingSample.lookingDownSeconds))"), ("count", "\(wellbeingCoach.lookingDownEpisodeCount(at: now))")])
            appendDatasetRow(rowKind: "sign", signKind: "headDown", at: now)
        }
        if TrollCareDataset.shouldWritePeriodicRow(
            lastPeriodicRowDate: lastPeriodicDatasetRowDate,
            now: now,
            isUserAtTheDesk: isUserAtTheMac && !wellbeingCoach.isOnBreak && !wellbeingCoach.isNapping
        ) {
            lastPeriodicDatasetRowDate = now
            appendDatasetRow(rowKind: "periodic", at: now)
        }
        for wellbeingEvent in wellbeingEvents {
            handle(wellbeingEvent, at: now)
        }
        refreshPanelStatus(at: now)
        refreshEdgeBar(now: now, isScreenLocked: isScreenLocked)
        refreshDashboard(now: now)
        runSelfReviewIfDue(now: now)

        let sittingMinutes = wellbeingCoach.sittingMinutes(at: now)
        if !wellbeingCoach.isOnBreak, sittingMinutes > 0, sittingMinutes % 5 == 0, sittingMinutes != lastLoggedSittingMinutes {
            lastLoggedSittingMinutes = sittingMinutes
            print("🧍 Wellbeing: sitting \(sittingMinutes) min (keys \(Int(secondsSinceKeyboard))s / mouse \(Int(secondsSinceMouse))s ago, face \(isFaceVisible.map { $0 ? "yes" : "no" } ?? "camera off"), focus \(latestFocusScores.combinedScore))")
        }
    }

    private func handle(_ wellbeingEvent: TrollWellbeingEvent, at now: Date) {
        switch wellbeingEvent {
        case .breakStarted:
            print("☕ Wellbeing: break started")
            logCareEvent(tag: .breakStarted, symbolName: "cup.and.saucer.fill", text: "Break started")
        case .userSteppedAway:
            print("🚶 Wellbeing: stepped away from the camera")
            logCareEvent(tag: .steppedAway, symbolName: "figure.walk.departure", text: "You stepped away from the desk")
        case .userCameBack(let awaySeconds):
            print("🚶 Wellbeing: came back after \(awaySeconds)s")
            logCareEvent(tag: .cameBack, symbolName: "figure.walk.arrival", text: "You came back after \(Self.durationText(seconds: awaySeconds))", values: [("seconds", "\(awaySeconds)")])
            // Greet only after a real absence (not a glance away), and say the
            // left-off note here so .breakEnded does not repeat it.
            didUserComeBackSinceLastCheck = true
            let awayStartDate = now.addingTimeInterval(-Double(awaySeconds))
            // They said where they were going: greet them knowing it, no question.
            if let declaredActivity = declaredActivityBeforeLeaving,
               now.timeIntervalSince(declaredActivity.date) <= TrollCareFeedback.secondsADeclaredActivityLasts,
               wellbeingCoach.isEnabled(.welcomeBack), isTrollFreeToTalk() {
                declaredActivityBeforeLeaving = nil
                if declaredActivity.activity == .meal, awaySeconds >= TrollReturnSentences.minutesAwayThatCanBeAMeal * 60 {
                    mealTracker.recordMealEatenAtTheDesk(at: awayStartDate)
                    Self.saveHabit(mealTracker, to: Self.mealHabitFileURL)
                }
                recordScenario(.welcomeBack, at: now)
                let backFromSentence = TrollReturnSentences.backFromSentence(activity: declaredActivity.activity, replyInIndonesian: replyInIndonesian())
                showPillNotice?(TrollCareMessageWriter.welcomeBackPillNotice(replyInIndonesian: replyInIndonesian()))
                logCareEvent(tag: .said, symbolName: "hand.wave.fill", text: "Said: \(backFromSentence)", values: [("scenario", TrollCareScenario.welcomeBack.rawValue)])
                sayToUser(backFromSentence, facts: "Before leaving the user told Troll they were going for: \(declaredActivity.activity.rawValue). They were away \(Self.durationText(seconds: awaySeconds)).")
                return
            }
            // A meal-length break around a meal time: ask, so a wrong guess is not learned.
            if awaySeconds >= TrollReturnSentences.minutesAwayThatCanBeAMeal * 60,
               let mealOfThisBreak = TrollMealTracker.meal(forBreakStartingAt: awayStartDate, calendar: .current),
               wellbeingCoach.isEnabled(.welcomeBack), wellbeingCoach.isEnabled(.meal),
               !isReminderInProgress, isTrollFreeToTalk(), let askUserYesNo {
                recordScenario(.welcomeBack, at: now)
                let shouldReplyInIndonesian = replyInIndonesian()
                let mealQuestion = TrollReturnSentences.mealQuestion(meal: mealOfThisBreak, replyInIndonesian: shouldReplyInIndonesian)
                print("🍽️ Wellbeing: back after \(awaySeconds / 60) min around \(mealOfThisBreak.rawValue) time — asking")
                logCareEvent(tag: .asked, symbolName: "fork.knife", text: "Asked: \(mealQuestion)", values: [("scenario", TrollCareScenario.meal.rawValue)])
                isReminderInProgress = true
                Task { @MainActor in
                    defer { self.isReminderInProgress = false }
                    let careAnswer = await askUserYesNo(
                        TrollCareMessage(kind: .ask, sentence: mealQuestion, facts: "The user was away \(awaySeconds / 60) minutes around their usual \(mealOfThisBreak.name(replyInIndonesian: false)) time. Troll counts it as that meal unless they say no."),
                        TrollReturnSentences.mealPillQuestion(meal: mealOfThisBreak, replyInIndonesian: shouldReplyInIndonesian)
                    )
                    self.logCareEvent(tag: .answered, symbolName: careAnswer == .yes ? "checkmark.circle.fill" : "xmark.circle", text: careAnswer == .yes ? "You said yes" : (careAnswer == .no ? "You said no / later" : "No answer"), values: [("answer", careAnswer == .yes ? "yes" : (careAnswer == .no ? "no" : "none"))])
                    if careAnswer == .no {
                        // Not a meal: it must not teach the meal time.
                        self.mealTracker.forgetMealBreak(startingNear: awayStartDate)
                        Self.saveHabit(self.mealTracker, to: Self.mealHabitFileURL)
                    }
                }
                return
            }
            if Double(awaySeconds) >= wellbeingCoach.settings.awaySecondsBeforeWelcomeBack, wellbeingCoach.isEnabled(.welcomeBack), isTrollFreeToTalk() {
                recordScenario(.welcomeBack, at: now)
                showPillNotice?(TrollCareMessageWriter.welcomeBackPillNotice(replyInIndonesian: replyInIndonesian()))
                var welcomeBackSentence = TrollCareMessageWriter.welcomeBackAfterSteppingAwaySentence(
                    awaySeconds: awaySeconds,
                    leftOffNote: leftOffNoteForWelcomeBack,
                    replyInIndonesian: replyInIndonesian()
                )
                // Good news, sometimes: a real break deserves a kind word.
                if TrollCareEncouragement.shouldPraiseBreak(awaySeconds: awaySeconds, lastPraiseDate: lastBreakPraiseDate, now: now) {
                    lastBreakPraiseDate = now
                    welcomeBackSentence += " " + TrollCareEncouragement.breakPraiseSentence(awayMinutes: max(1, awaySeconds / 60), replyInIndonesian: replyInIndonesian())
                }
                leftOffNoteForWelcomeBack = nil
                print("🧍 Welcome back: \(welcomeBackSentence)")
                logCareEvent(tag: .said, symbolName: "hand.wave.fill", text: "Said: \(welcomeBackSentence)", values: [("scenario", TrollCareScenario.welcomeBack.rawValue)])
                sayToUser(welcomeBackSentence, facts: "The camera lost the user's face and nothing was typed for \(awaySeconds) seconds; they just came back.")
            }
        case .breakEnded(let awayMinutes):
            print("☕ Wellbeing: back after \(awayMinutes) min")
            logCareEvent(tag: .breakEnded, symbolName: "cup.and.saucer", text: "Break over — \(awayMinutes) min away", values: [("minutes", "\(awayMinutes)")])
            lastLoggedSittingMinutes = -1
            // A long break near a meal time teaches Troll when this user eats.
            mealTracker.recordBreak(startDate: now.addingTimeInterval(-Double(awayMinutes) * 60), minutes: awayMinutes)
            Self.saveHabit(mealTracker, to: Self.mealHabitFileURL)
            if let leftOffNote = leftOffNoteForWelcomeBack {
                leftOffNoteForWelcomeBack = nil
                if wellbeingCoach.isEnabled(.welcomeBack), isTrollFreeToTalk() {
                    recordScenario(.welcomeBack, at: now)
                    showPillNotice?(TrollCareMessageWriter.welcomeBackPillNotice(replyInIndonesian: replyInIndonesian()))
                    sayToUser(TrollCareMessageWriter.welcomeBackSentence(leftOffNote: leftOffNote, awayMinutes: awayMinutes, replyInIndonesian: replyInIndonesian()))
                }
            }
        case .napOver:
            wakeUserAfterNap()
        case .careNoticeDue(let careNudge):
            // Step 1 of a gentle reminder: a few words in the pill, no voice.
            let noticeText = TrollCareMessageWriter.pillNotice(for: careNudge, replyInIndonesian: replyInIndonesian(), settings: wellbeingCoach.settings)
            print("🧍 Care notice (\(careNudge.rawValue), silent): \(noticeText)")
            logCareEvent(tag: .noticeShown, symbolName: careNudge.scenario.systemIconName, text: "Shown silently: \(noticeText)", values: [("scenario", careNudge.scenario.rawValue)])
            recordScenario(careNudge.scenario, at: now)
            appendDatasetRow(rowKind: "notice", signKind: careNudge.rawValue, at: now)
            showPillNotice?(noticeText)
        case .careNoticeHeeded(let careNudge):
            print("🧍 Care notice (\(careNudge.rawValue)) followed — nothing said")
            logCareEvent(tag: .heeded, symbolName: "checkmark.circle", text: "You followed “\(careNudge.scenario.title)” without a word from Troll", values: [("scenario", careNudge.scenario.rawValue)])
            appendDatasetRow(rowKind: "heeded", signKind: careNudge.rawValue, at: now)
        case .careNudgeDue(let careNudge):
            deliverCareNudge(careNudge, at: now)
        case .careReminderDue(let careReason):
            if case .mealTime(let askedMeal) = careReason {
                mealTracker.markAsked(askedMeal, at: now)
                Self.saveHabit(mealTracker, to: Self.mealHabitFileURL)
            }
            isReminderInProgress = true
            Task { @MainActor in
                await self.deliverCareReminder(for: careReason)
                self.isReminderInProgress = false
            }
        }
    }

    // MARK: - Saying it

    private func deliverCareReminder(for coachReason: TrollCareReason) async {
        let reminderStartDate = Date()
        let sittingMinutesWhenAsked = wellbeingCoach.sittingMinutes(at: reminderStartDate)
        let calendarStatus = TrollCalendarTools.meetingStatus(now: reminderStartDate)
        if calendarStatus.isInMeetingNow {
            print("🧍 Care reminder postponed: a calendar meeting is happening now")
            logCareEvent(tag: .postponed, symbolName: "person.2.fill", text: "Reminder postponed — meeting in the calendar")
            wellbeingCoach.postponeReminder(at: reminderStartDate)
            return
        }
        // Late at night with nothing planned (no calendar access counts as
        // nothing planned): suggest stopping for today instead of a nap.
        let careReason = wellbeingCoach.isEnabled(.lateNight)
            ? TrollCarePolicy.reasonConsideringTheTime(
                coachReason,
                now: reminderStartDate,
                upcomingEventCount: calendarStatus.upcomingEventCount ?? 0,
                lastLateNightSuggestionDate: lastLateNightSuggestionDate,
                lateNightStartMinute: wellbeingCoach.settings.lateNightStartMinute
            )
            : coachReason
        if case .lateNightStop = careReason { lastLateNightSuggestionDate = reminderStartDate }
        let shouldReplyInIndonesian = replyInIndonesian()
        let napMinutes = Self.napMinutes
        let recentWork = appTimeTracker.timeSpent(since: reminderStartDate.addingTimeInterval(-Self.recentWorkWindowInSeconds), until: reminderStartDate)

        var spokenReminder = TrollCareMessageWriter.fallbackSpokenReminder(for: careReason, replyInIndonesian: shouldReplyInIndonesian, napMinutes: napMinutes)
        // Eyes, phone and night checks speak at once (fixed caring sentence);
        // sitting reminders can take a second for a personal sentence.
        if case .sittingTooLong = careReason, let modelReminder = await writeWithCareModel(
            systemPrompt: TrollCareMessageWriter.systemPrompt(replyInIndonesian: shouldReplyInIndonesian),
            userMessage: TrollCareMessageWriter.userMessage(
                careReason: careReason,
                recentWork: recentWork,
                smoothedAttentionScore: latestFocusScores.combinedScore,
                nextEventDescription: calendarStatus.nextEventDescription,
                reactionSummary: [TrollCareLearning.reactionSummary(history: careHistory, now: reminderStartDate), careLessonsText.map { "What Troll learned about caring for this user:\n" + $0 }]
                    .compactMap { $0 }
                    .joined(separator: "\n")
                    .nilIfEmptyText,
                now: reminderStartDate
            ),
            maximumOutputTokens: 160
        ) {
            spokenReminder = modelReminder
        }

        // The user may have started talking to Troll while the text was written.
        // Asleep at the desk: an alarm sound first, then the same voice as
        // every other check (the user asked for one voice, not a mix).
        let isUrgentCheck: Bool
        if case .dozingOff = coachReason { isUrgentCheck = true } else { isUrgentCheck = false }
        guard isUrgentCheck ? isTrollFreeForUrgentCheck() : isTrollFreeToTalk(), let askUserYesNo else {
            print("🧍 Care reminder postponed: Troll became busy")
            wellbeingCoach.postponeReminder(at: Date())
            return
        }
        print("🧍 Care check (\(careReason)): \(spokenReminder)")
        logCareEvent(tag: .asked, symbolName: "bubble.left.fill", text: "Asked: \(spokenReminder)", values: [("scenario", TrollCareScenario.scenario(for: careReason).rawValue)])
        recordScenario(TrollCareScenario.scenario(for: careReason), at: Date())
        // The sensors at the moment of asking are what a model would see.
        let featuresWhenAsked = currentCareFeatures(now: Date(), upcomingEventCount: calendarStatus.upcomingEventCount)
        if isUrgentCheck {
            NSSound(named: "Hero")?.play()
            try? await Task.sleep(nanoseconds: 700_000_000) // let the alarm be heard before the voice
        }
        let careAnswer = await askUserYesNo(
            TrollCareMessage(
                kind: isUrgentCheck ? .warn : .ask,
                sentence: spokenReminder,
                facts: TrollCareMessageWriter.reasonDescription(careReason)
            ),
            TrollCareMessageWriter.pillQuestion(for: careReason, replyInIndonesian: shouldReplyInIndonesian)
        )
        let answeredYes = careAnswer == .yes
        print("🧍 Care check answer: \(careAnswer.rawValue)")
        switch careAnswer {
        case .yes: logCareEvent(tag: .answered, symbolName: "checkmark.circle.fill", text: "You said yes", values: [("answer", "yes")])
        case .no: logCareEvent(tag: .answered, symbolName: "xmark.circle", text: "You said no / later", values: [("answer", "no")])
        case .noAnswer: logCareEvent(tag: .answered, symbolName: "questionmark.circle", text: "No answer", values: [("answer", "none")])
        }
        writeDatasetRow(TrollCareDatasetRow(
            date: Date(),
            rowKind: "check",
            reasonKind: TrollCareHistoryEntry.reasonKind(for: careReason),
            signKind: nil,
            answer: careAnswer,
            features: featuresWhenAsked
        ))
        let isBreakAnswer: Bool
        switch careReason {
        case .lookingDownOften, .distracted, .mealTime, .scattered, .stuck, .awayFromScreen: isBreakAnswer = false
        case .sittingTooLong, .lookingTired, .dozingOff, .lateNightStop: isBreakAnswer = answeredYes
        }
        rememberAnswer(careReason: careReason, sittingMinutes: sittingMinutesWhenAsked, acceptedBreak: isBreakAnswer, at: Date())

        let followUpSentence = TrollCareMessageWriter.answerFollowUpSentence(
            for: careReason,
            answeredYes: answeredYes,
            replyInIndonesian: shouldReplyInIndonesian,
            napMinutes: napMinutes
        )
        switch careReason {
        case .sittingTooLong:
            wellbeingCoach.recordReminderAnswer(acceptedBreak: answeredYes, at: Date())
            guard answeredYes else {
                // Honest back-off: the third "later" in a row — say that Troll stops asking.
                if wellbeingCoach.isQuietAboutBreaks {
                    print("🧍 Wellbeing: three \"later\"s — quiet about breaks until a real one")
                    logCareEvent(tag: .wentQuiet, symbolName: "bell.slash", text: "Break reminders stop until you have really taken a break")
                    showPillNotice?(TrollCareEncouragement.goingQuietPillNotice(replyInIndonesian: shouldReplyInIndonesian))
                    if careAnswer == .no {
                        sayToUser(TrollCareEncouragement.goingQuietSentence(replyInIndonesian: shouldReplyInIndonesian))
                    }
                }
                return
            }
            let leftOffNote = await writeLeftOffNote(recentWork: recentWork, replyInIndonesian: shouldReplyInIndonesian, reminderStartDate: reminderStartDate)
            leftOffNoteForWelcomeBack = leftOffNote
            sayToUser(TrollCareMessageWriter.breakAcceptedSentence(leftOffNote: leftOffNote, replyInIndonesian: shouldReplyInIndonesian))
        case .lookingTired, .dozingOff:
            if answeredYes {
                wellbeingCoach.startNap(at: Date(), minutes: napMinutes)
                let wakeUpTimeText = Date().addingTimeInterval(Double(napMinutes) * 60).formatted(date: .omitted, time: .shortened)
                print("😴 Nap started: \(napMinutes) min, wake-up at \(wakeUpTimeText)")
                logCareEvent(tag: .napStarted, symbolName: "bed.double.fill", text: "Nap \(napMinutes) min — wake-up at \(wakeUpTimeText)", values: [("minutes", "\(napMinutes)")])
            } else {
                wellbeingCoach.finishCheck()
                // "No" = not tired: believed for 20 minutes (falling asleep is never muted).
                if careAnswer == .no, case .lookingTired = careReason {
                    wellbeingCoach.muteTiredChecks(at: Date())
                }
            }
            if let followUpSentence { sayToUser(followUpSentence) }
        case .lookingDownOften:
            wellbeingCoach.finishCheck()
            if let followUpSentence { sayToUser(followUpSentence) }
            if !answeredYes {
                leftOffNoteForWelcomeBack = await writeLeftOffNote(recentWork: recentWork, replyInIndonesian: shouldReplyInIndonesian, reminderStartDate: reminderStartDate)
            }
        case .lateNightStop:
            if answeredYes {
                wellbeingCoach.recordReminderAnswer(acceptedBreak: true, at: Date())
                let leftOffNote = await writeLeftOffNote(recentWork: recentWork, replyInIndonesian: shouldReplyInIndonesian, reminderStartDate: reminderStartDate)
                sayToUser(TrollCareMessageWriter.goodNightSentence(leftOffNote: leftOffNote, replyInIndonesian: shouldReplyInIndonesian))
            } else {
                wellbeingCoach.finishCheck()
                if let followUpSentence { sayToUser(followUpSentence) }
            }
        case .mealTime:
            wellbeingCoach.finishCheck()
            if careAnswer != .noAnswer, let followUpSentence { sayToUser(followUpSentence) }
            if careAnswer == .no {
                leftOffNoteForWelcomeBack = await writeLeftOffNote(recentWork: recentWork, replyInIndonesian: shouldReplyInIndonesian, reminderStartDate: reminderStartDate)
            }
        case .distracted, .scattered:
            wellbeingCoach.finishCheck()
            // "No" = resting on purpose: stop asking for an hour. No answer
            // at all is not a "no" — the normal 30-minute spacing applies.
            if careAnswer == .no { wellbeingCoach.muteDistractionChecks(at: Date()) }
            if careAnswer != .noAnswer, let followUpSentence { sayToUser(followUpSentence) }
        case .stuck:
            wellbeingCoach.finishCheck()
            if answeredYes {
                // Care hands over to action: Troll looks at the screen with the user.
                print("🛟 Wellbeing: the user wants help — Troll looks at the screen")
                logCareEvent(tag: .said, symbolName: "lifepreserver", text: "You said yes to help — Troll looks at your screen", values: [("scenario", TrollCareScenario.stuck.rawValue)])
                offerHelpWithTheScreen?()
            } else if careAnswer == .no {
                wellbeingCoach.muteStuckOffers(at: Date())
                if let followUpSentence { sayToUser(followUpSentence) }
            }
        case .awayFromScreen:
            wellbeingCoach.finishCheck()
            if careAnswer == .no {
                wellbeingCoach.muteAwayFromScreenChecks(at: Date())
                if let lessonText = TrollCareFeedback.lessonText(correction: .workingOffScreen, activity: .none, timing: nil, note: "", timeText: Date().formatted(date: .omitted, time: .shortened)) {
                    careLessons.recordUserFeedback(lessonText, at: Date())
                    Self.saveHabit(careLessons, to: Self.careLessonsFileURL)
                }
            }
            if careAnswer != .noAnswer, let followUpSentence { sayToUser(followUpSentence) }
        }
    }

    /// Eye rest, too close, dim light: one sentence, no question. Dropped
    /// (not queued) if Troll became busy — a gentle reminder can wait for
    /// the next time.
    private func deliverCareNudge(_ careNudge: TrollCareNudge, at now: Date) {
        guard isTrollFreeToTalk() else {
            print("🧍 Care nudge (\(careNudge.rawValue)) skipped: Troll became busy")
            return
        }
        let nudgeSentence = TrollCareMessageWriter.nudgeSentence(for: careNudge, replyInIndonesian: replyInIndonesian(), settings: wellbeingCoach.settings)
        print("🧍 Care nudge (\(careNudge.rawValue)): \(nudgeSentence)")
        logCareEvent(tag: .said, symbolName: careNudge.scenario.systemIconName, text: "Said: \(nudgeSentence)", values: [("scenario", careNudge.scenario.rawValue)])
        // (Counted for today when its silent notice was shown.)
        appendDatasetRow(rowKind: "nudge", signKind: careNudge.rawValue, at: now)
        showPillNotice?(TrollCareMessageWriter.pillNotice(for: careNudge, replyInIndonesian: replyInIndonesian(), settings: wellbeingCoach.settings))
        sayToUser(nudgeSentence, facts: TrollCareMessage.facts(for: careNudge, settings: wellbeingCoach.settings))
    }

    private func recordScenario(_ careScenario: TrollCareScenario, at date: Date) {
        scenarioTally.record(careScenario, at: date)
        Self.saveScenarioTally(scenarioTally)
    }

    /// The nap is over: a sound and a voice, and once more after 45 s if the
    /// eyes are still closed (or, without the camera, nothing was touched).
    private func wakeUserAfterNap() {
        let napMinutes = Self.napMinutes
        let shouldReplyInIndonesian = replyInIndonesian()
        print("⏰ Nap over — waking the user")
        logCareEvent(tag: .napOver, symbolName: "alarm.fill", text: "Nap over — waking you up")
        NSSound(named: "Glass")?.play()
        sayToUser(TrollCareMessageWriter.wakeUpSentence(napMinutes: napMinutes, isSecondTry: false, replyInIndonesian: shouldReplyInIndonesian))
        wakeUpFollowUpTask?.cancel()
        wakeUpFollowUpTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard let self, !Task.isCancelled else { return }
            let areEyesStillClosed = self.isCameraRunning
                && self.latestAttentionResult?.isFaceVisible == true
                && (self.latestAttentionResult?.eyesClosedSeconds ?? 0) >= 2
            let isNothingTouched = !self.isCameraRunning
                && min(Self.secondsSinceLastKeyboardInput(), Self.secondsSinceLastMouseInput()) >= 40
            guard areEyesStillClosed || isNothingTouched else { return }
            print("⏰ Second wake-up (eyes still closed / nothing touched)")
            self.logCareEvent(tag: .napOver, symbolName: "alarm.waves.left.and.right.fill", text: "Second wake-up")
            NSSound(named: "Hero")?.play()
            self.sayToUser(TrollCareMessageWriter.wakeUpSentence(napMinutes: napMinutes, isSecondTry: true, replyInIndonesian: shouldReplyInIndonesian))
        }
    }

    /// One sentence on what the user was doing, kept in today's journal so
    /// Troll (and search_memory) can bring them back to it.
    private func writeLeftOffNote(recentWork: [TrollAppTimeTracker.TimeSpent], replyInIndonesian shouldReplyInIndonesian: Bool, reminderStartDate: Date) async -> String? {
        let recentWorkLines = TrollCareMessageWriter.recentWorkLines(recentWork, limit: 8)
        var leftOffNote = TrollCareMessageWriter.fallbackLeftOffNote(recentWork: recentWork, replyInIndonesian: shouldReplyInIndonesian)
        var noteModelName = "rules"
        if !recentWorkLines.isEmpty, let modelNote = await writeWithCareModel(
            systemPrompt: TrollCareMessageWriter.leftOffSystemPrompt(replyInIndonesian: shouldReplyInIndonesian),
            userMessage: "Windows the user had in front, last 45 minutes:\n" + recentWorkLines.joined(separator: "\n"),
            maximumOutputTokens: 80
        ) {
            leftOffNote = modelNote
            noteModelName = careWriterEndpoint()?.modelName ?? noteModelName
        }
        guard let leftOffNote else { return nil }
        TrollDailyMemory.append(TrollDailyMemory.TaskRecord(
            startDate: reminderStartDate,
            userRequest: "Break — where the user left off",
            stepSummaries: recentWorkLines,
            resultReport: leftOffNote,
            didSucceed: true,
            durationInSeconds: Date().timeIntervalSince(reminderStartDate),
            modelName: noteModelName,
            costInDollars: nil
        ))
        print("📝 Left-off note: \(leftOffNote)")
        logCareEvent(tag: .noted, symbolName: "note.text", text: "Noted: \(leftOffNote)")
        return leftOffNote
    }

    /// The fast cloud model, spend counted. nil on Local brain or failure
    /// (the caller then uses its fixed sentence).
    private func writeWithCareModel(systemPrompt: String, userMessage: String, maximumOutputTokens: Int, returnsRawText: Bool = false) async -> String? {
        guard let careEndpoint = careWriterEndpoint() else { return nil }
        let requestStartDate = Date()
        do {
            let careReply = try await ChatCompletionsClient(endpoint: careEndpoint).complete(
                messages: [
                    ["role": "system", "content": systemPrompt],
                    ["role": "user", "content": userMessage]
                ],
                tools: [],
                maximumOutputTokens: maximumOutputTokens
            )
            let replyCostInDollars = careReply.reportedCostInDollars.flatMap { $0 > 0 ? $0 : nil }
                ?? TrollSpendTracker.estimatedCostInDollars(
                    modelName: careEndpoint.modelName,
                    promptTokens: careReply.promptTokens,
                    cachedPromptTokens: careReply.cachedPromptTokens,
                    completionTokens: careReply.completionTokens
                ) ?? 0
            TrollSpendTracker.addSpend(replyCostInDollars)
            print("🧍 Care text by \(careEndpoint.modelName) in \(String(format: "%.1f", Date().timeIntervalSince(requestStartDate)))s, ≈$\(String(format: "%.4f", replyCostInDollars))")
            // (The self-review reads JSON; spoken sentences are cleaned for the voice.)
            return returnsRawText ? careReply.textContent : TrollCareMessageWriter.cleanedSpokenText(careReply.textContent)
        } catch {
            print("⚠️ Care text failed (\(error.localizedDescription)) — using the fixed sentence")
            return nil
        }
    }

    // MARK: - Learning from answers

    private func rememberAnswer(careReason: TrollCareReason, sittingMinutes: Int, acceptedBreak: Bool, at date: Date) {
        careHistory.append(TrollCareHistoryEntry(
            date: date,
            reasonKind: TrollCareHistoryEntry.reasonKind(for: careReason),
            sittingMinutes: sittingMinutes,
            reminderLimitMinutes: wellbeingCoach.settings.sittingLimitMinutes,
            acceptedBreak: acceptedBreak
        ))
        if careHistory.count > TrollCareLearning.maximumHistoryEntries {
            careHistory.removeFirst(careHistory.count - TrollCareLearning.maximumHistoryEntries)
        }
        Self.saveCareHistory(careHistory)
        applyLearnedSittingLimitIfAny(now: date)
    }

    /// Hermes-style self-improvement for timing — only while the user has not
    /// picked the minutes themselves.
    private func applyLearnedSittingLimitIfAny(now: Date) {
        guard !UserDefaults.standard.bool(forKey: Self.sittingLimitSetByUserDefaultsKey),
              let learnedLimitMinutes = TrollCareLearning.learnedSittingLimit(
                history: careHistory,
                currentLimitMinutes: wellbeingCoach.settings.sittingLimitMinutes,
                now: now
              ) else { return }
        wellbeingCoach.settings.sittingLimitMinutes = learnedLimitMinutes
        UserDefaults.standard.set(learnedLimitMinutes, forKey: Self.sittingLimitMinutesDefaultsKey)
        learnedLimitNote = "Troll learned from the user's answers this week that they usually stop after about \(learnedLimitMinutes) min, so it now suggests breaks at \(learnedLimitMinutes) min."
        print("🧠 Wellbeing learned: break reminder moved to \(learnedLimitMinutes) min (the first reminder was mostly answered 'later')")
        logCareEvent(tag: .learned, symbolName: "brain.head.profile", text: "Learned: you usually stop around \(learnedLimitMinutes) min — reminders now at \(learnedLimitMinutes)")
    }

    private static func loadCareHistory() -> [TrollCareHistoryEntry] {
        guard let historyData = try? Data(contentsOf: careHistoryFileURL) else { return [] }
        let historyDecoder = JSONDecoder()
        historyDecoder.dateDecodingStrategy = .iso8601
        return (try? historyDecoder.decode([TrollCareHistoryEntry].self, from: historyData)) ?? []
    }

    private static func saveCareHistory(_ careHistory: [TrollCareHistoryEntry]) {
        guard TrollDailyMemory.isRecordingEnabled else { return }
        let historyEncoder = JSONEncoder()
        historyEncoder.dateEncodingStrategy = .iso8601
        historyEncoder.outputFormatting = [.prettyPrinted]
        do {
            try FileManager.default.createDirectory(at: TrollDailyMemory.memoryDirectoryURL, withIntermediateDirectories: true)
            try historyEncoder.encode(careHistory).write(to: careHistoryFileURL, options: .atomic)
        } catch {
            print("⚠️ Wellbeing: could not save care history (\(error.localizedDescription))")
        }
    }

    /// The habits Troll Care learns (typing pace, meal times): small JSON files.
    private static func loadHabit<Habit: Decodable>(_ habitType: Habit.Type, from habitFileURL: URL) -> Habit? {
        guard let habitData = try? Data(contentsOf: habitFileURL) else { return nil }
        let habitDecoder = JSONDecoder()
        habitDecoder.dateDecodingStrategy = .iso8601
        return try? habitDecoder.decode(habitType, from: habitData)
    }

    private static func saveHabit<Habit: Encodable>(_ habit: Habit, to habitFileURL: URL) {
        guard TrollDailyMemory.isRecordingEnabled else { return }
        let habitEncoder = JSONEncoder()
        habitEncoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: TrollDailyMemory.memoryDirectoryURL, withIntermediateDirectories: true)
            try habitEncoder.encode(habit).write(to: habitFileURL, options: .atomic)
        } catch {
            print("⚠️ Wellbeing: could not save \(habitFileURL.lastPathComponent) (\(error.localizedDescription))")
        }
    }

    /// Yesterday in one line of facts, for the morning briefing — from the
    /// tagged care log and the dataset's "at the desk" rows. nil = nothing to tell.
    func yesterdayRecapForBriefing(now: Date = Date()) -> String? {
        guard let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) else { return nil }
        let careLogText = (try? String(contentsOf: Self.careLogFileURL(for: yesterday), encoding: .utf8)) ?? ""
        let recapCounts = TrollCareDailyRecap.counts(fromLogLines: careLogText.split(separator: "\n").map(String.init))
        // One "periodic" dataset row is written every 5 minutes at the desk.
        let datasetText = (try? String(contentsOf: Self.careDatasetFileURL, encoding: .utf8)) ?? ""
        let periodicRowsYesterday = datasetText.split(separator: "\n").filter { datasetLine in
            guard let datasetRow = TrollCareDataset.row(fromJSONLine: String(datasetLine)) else { return false }
            return datasetRow.rowKind == "periodic" && Calendar.current.isDate(datasetRow.date, inSameDayAs: yesterday)
        }.count
        let deskMinutes = Int(Double(periodicRowsYesterday) * TrollCareDataset.secondsBetweenPeriodicRows / 60)
        return TrollCareDailyRecap.text(counts: recapCounts, deskMinutes: deskMinutes > 0 ? deskMinutes : nil)
    }

    private static func loadScenarioTally() -> TrollCareScenarioTally {
        guard let tallyData = try? Data(contentsOf: scenarioTallyFileURL) else { return TrollCareScenarioTally() }
        let tallyDecoder = JSONDecoder()
        tallyDecoder.dateDecodingStrategy = .iso8601
        return (try? tallyDecoder.decode(TrollCareScenarioTally.self, from: tallyData)) ?? TrollCareScenarioTally()
    }

    private static func saveScenarioTally(_ scenarioTally: TrollCareScenarioTally) {
        guard TrollDailyMemory.isRecordingEnabled else { return }
        let tallyEncoder = JSONEncoder()
        tallyEncoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: TrollDailyMemory.memoryDirectoryURL, withIntermediateDirectories: true)
            try tallyEncoder.encode(scenarioTally).write(to: scenarioTallyFileURL, options: .atomic)
        } catch {
            print("⚠️ Wellbeing: could not save today's scenario counts (\(error.localizedDescription))")
        }
    }

    // MARK: - Dataset (numbers only, for a personal model later)

    /// Everything the sensors say right now, as numbers.
    private func currentCareFeatures(now: Date, upcomingEventCount: Int?) -> TrollCareFeatures {
        let freshAttentionResult = latestAttentionResult.flatMap {
            isCameraRunning && now.timeIntervalSince($0.date) <= Self.cameraReadingStaleAfterSeconds ? $0 : nil
        }
        let freshBodyReading = latestBodyReading.flatMap {
            isCameraRunning && now.timeIntervalSince($0.date) <= Self.cameraReadingStaleAfterSeconds && $0.isBodyVisible ? $0 : nil
        }
        let distractionSeconds = appTimeTracker
            .timeSpent(since: now.addingTimeInterval(-Self.recentWorkWindowInSeconds), until: now)
            .filter { $0.distractionKeyword != nil }
            .reduce(0) { $0 + $1.seconds }
        return TrollCareFeatures(
            hourOfDay: Calendar.current.component(.hour, from: now),
            weekday: Calendar.current.component(.weekday, from: now),
            isLateNight: TrollCarePolicy.isLateNight(now),
            sittingMinutes: wellbeingCoach.sittingMinutes(at: now),
            isOnBreak: wellbeingCoach.isOnBreak,
            isNapping: wellbeingCoach.isNapping,
            isCameraOn: isCameraRunning,
            isFaceVisible: freshAttentionResult?.isFaceVisible,
            eyesClosedShareLastMinute: TrollCareDataset.rounded(freshAttentionResult?.eyesClosedShareLastMinute),
            blinksPerMinute: TrollCareDataset.rounded(freshAttentionResult?.blinksPerMinute),
            eyeClosuresLastTenMinutes: wellbeingCoach.drowsyEpisodeCount(at: now),
            yawnsLastTenMinutes: wellbeingCoach.yawnCount(at: now),
            headDownEpisodesLastFifteenMinutes: wellbeingCoach.lookingDownEpisodeCount(at: now),
            headDownSecondsNow: TrollCareDataset.rounded(freshAttentionResult?.lookingDownSeconds),
            mouthOpenness: TrollCareDataset.rounded(freshAttentionResult?.mouthOpenness),
            cameraAttentionScore: freshAttentionResult == nil ? nil : attentionAnalyzer.smoothedAttentionScore,
            focusScore: latestFocusScores.combinedScore,
            keyboardScore: latestFocusScores.keyboardScore,
            mouseScore: latestFocusScores.mouseScore,
            windowScore: latestFocusScores.windowScore,
            secondsSinceKeyboard: TrollCareDataset.rounded(Self.secondsSinceLastKeyboardInput()) ?? 0,
            secondsSinceMouse: TrollCareDataset.rounded(Self.secondsSinceLastMouseInput()) ?? 0,
            distractionMinutesLastFortyFiveMinutes: TrollCareDataset.rounded(distractionSeconds / 60) ?? 0,
            upcomingEventCount: upcomingEventCount,
            browEyeGap: TrollCareDataset.rounded(freshAttentionResult == nil ? nil : latestFaceReading?.browEyeGap),
            isInDeepFocus: isInDeepFocusNow,
            switchesPerMinute: TrollCareDataset.rounded(latestWindowSwitching.switchesPerMinute),
            scatteredDegree: TrollCareDataset.rounded(latestWindowSwitching.scatteredDegree),
            stuckDegree: TrollCareDataset.rounded(latestStuckDegree),
            messagingChecks: latestWindowSwitching.messagingChecks,
            helpVisits: latestWindowSwitching.helpVisits,
            secondsTalkingLastMinute: isSoundListeningEnabled ? TrollCareDataset.rounded(soundTimeline.seconds(of: .talking, inLast: 60, now: now)) : nil,
            isConversationInTheRoom: isSoundListeningEnabled ? latestSoundSignals.isConversationInTheRoom : nil,
            coughsLastHalfHour: isSoundListeningEnabled ? latestSoundSignals.coughsInHalfAnHour : nil,
            areArmsRaised: freshBodyReading.map { TrollBodyGeometry.areArmsRaised($0) },
            isStanding: freshBodyReading == nil ? nil : bodyMotionAnalyzer.isStanding,
            areHandsTogetherInFrontOfChest: freshBodyReading.map { TrollBodyGeometry.areHandsTogetherInFrontOfChest($0) },
            phoneConfidence: TrollCareDataset.rounded(recentPhoneConfidence(at: now)),
            gazeSpread: TrollCareDataset.rounded(freshAttentionResult == nil ? nil : zoneOutDetector.gazeSpread(at: now)),
            zonedOutSeconds: freshAttentionResult == nil ? nil : TrollCareDataset.rounded(zoneOutDetector.zonedOutSince.map { now.timeIntervalSince($0) } ?? 0)
        )
    }

    private func appendDatasetRow(rowKind: String, signKind: String? = nil, signSeconds: Double? = nil, at date: Date) {
        guard areRemindersEnabled else { return }
        writeDatasetRow(TrollCareDatasetRow(
            date: date,
            rowKind: rowKind,
            reasonKind: nil,
            signKind: signKind,
            signSeconds: TrollCareDataset.rounded(signSeconds),
            answer: nil,
            features: currentCareFeatures(now: date, upcomingEventCount: TrollCalendarTools.meetingStatus(now: date).upcomingEventCount)
        ))
    }

    /// The whole story of an eye closure in the log, not just the 3 s / 15 s
    /// / 60 s levels: a line every 3 seconds while it lasts (every 10 s after
    /// half a minute) and its total length when the eyes open again.
    private func logEyeClosureProgress(_ attentionResult: TrollAttentionResult, faceReading: TrollFaceReading) {
        if let endedEyeClosureSeconds = attentionResult.endedEyeClosureSeconds {
            lastLoggedClosureProgressStep = 0
            guard endedEyeClosureSeconds >= TrollAttentionAnalyzer.drowsyAfterEyesClosedSeconds else { return }
            let closureLengthText = String(format: "%.1f", endedEyeClosureSeconds)
            let endReasonText = attentionResult.isFaceVisible ? "eyes open again" : "face left the camera"
            print("👁️ Wellbeing: eye closure ended after \(closureLengthText)s (\(endReasonText))")
            logCareEvent(tag: .eyeClosureEnded, symbolName: "eye.fill", text: "Eyes were closed \(closureLengthText) s in total (\(endReasonText))", values: [("seconds", closureLengthText)])
            appendDatasetRow(rowKind: "sign", signKind: "eyesClosedEnded", signSeconds: endedEyeClosureSeconds, at: faceReading.date)
            return
        }
        guard attentionResult.isFaceVisible, !attentionResult.areEyesOpen else { return }
        let closedSeconds = attentionResult.eyesClosedSeconds
        let secondsPerStep: TimeInterval = closedSeconds < 30 ? 3 : 10
        let progressStep = closedSeconds < 30 ? Int(closedSeconds / 3) : 10 + Int((closedSeconds - 30) / 10)
        guard progressStep > lastLoggedClosureProgressStep else { return }
        lastLoggedClosureProgressStep = progressStep
        // The 3 s, 15 s and 60 s marks already have their own "→ level" line.
        guard closedSeconds >= 2 * secondsPerStep, attentionResult.newlyReachedDrowsiness == nil else { return }
        print("😴 Wellbeing: eyes still closed \(Int(closedSeconds))s (openness \(String(format: "%.3f", faceReading.eyeOpenness ?? -1)), closed below \(String(format: "%.3f", (attentionAnalyzer.openEyeLevel ?? 0) * TrollAttentionAnalyzer.closedShareOfOpenEyeLevel)))")
        logCareEvent(tag: .eyesStillClosed, symbolName: "eye.slash", text: "Eyes still closed \(Int(closedSeconds)) s", values: [("seconds", "\(Int(closedSeconds))")])
    }

    private func writeDatasetRow(_ datasetRow: TrollCareDatasetRow) {
        guard TrollDailyMemory.isRecordingEnabled, let jsonLine = TrollCareDataset.jsonLine(for: datasetRow) else { return }
        do {
            try FileManager.default.createDirectory(at: TrollDailyMemory.memoryDirectoryURL, withIntermediateDirectories: true)
            let lineData = Data((jsonLine + "\n").utf8)
            if FileManager.default.fileExists(atPath: Self.careDatasetFileURL.path) {
                let datasetFileHandle = try FileHandle(forWritingTo: Self.careDatasetFileURL)
                try datasetFileHandle.seekToEnd()
                try datasetFileHandle.write(contentsOf: lineData)
                try datasetFileHandle.close()
            } else {
                try lineData.write(to: Self.careDatasetFileURL)
            }
            datasetRowCount += 1
            if datasetRow.rowKind != "periodic" {
                print("📊 Dataset row \(datasetRowCount): \(datasetRow.rowKind) \(datasetRow.reasonKind ?? datasetRow.signKind ?? "")\(datasetRow.answer.map { " → \($0.rawValue)" } ?? "")")
            }
        } catch {
            print("⚠️ Wellbeing: could not write the dataset (\(error.localizedDescription))")
        }
    }

    private static func countDatasetRows() -> Int {
        guard let datasetText = try? String(contentsOf: careDatasetFileURL, encoding: .utf8) else { return 0 }
        return datasetText.split(separator: "\n").count
    }

    // MARK: - Camera

    private func handleFaceReading(_ faceReading: TrollFaceReading) {
        guard isCameraRunning else { return }
        // Whoever types or moves the mouse is awake, whatever the eyes read.
        var faceReading = faceReading
        faceReading.isInputActive = min(Self.secondsSinceLastKeyboardInput(), Self.secondsSinceLastMouseInput()) < 2
        // Talking (to Troll, or heard by the sound types) opens the mouth too: not a yawn.
        faceReading.isUserSpeaking = isUserSpeakingRecently()
            || (isSoundListeningEnabled && soundTimeline.seconds(of: .talking, inLast: 3, now: faceReading.date) >= 1.5)
        let attentionResult = attentionAnalyzer.analyze(faceReading)
        latestAttentionResult = attentionResult
        latestFaceReading = faceReading
        // Zoned out (recorded only): the gaze and head of every frame.
        zoneOutDetector.recordLook(
            date: faceReading.date,
            gazeRatio: attentionResult.isFaceVisible ? faceReading.gazeRatio : nil,
            headYawInRadians: faceReading.headYawInRadians,
            headPitchInRadians: faceReading.headPitchInRadians,
            areEyesOpen: attentionResult.areEyesOpen
        )
        if attentionResult.didRelearnEyeLevels {
            print("👁️ Wellbeing: eyes read as closed half of the last minute while the hands were busy — learning the eye levels again")
            logCareEvent(tag: .eyesRelearned, symbolName: "arrow.triangle.2.circlepath", text: "Learning your eye levels again — they read as closed while you were typing")
        }
        if let newlyReachedDrowsiness = attentionResult.newlyReachedDrowsiness {
            drowsinessLevelsSinceLastCheck.append(newlyReachedDrowsiness)
            let headPitchText = faceReading.headPitchInRadians.map { String(format: "%.2f", $0) } ?? "?"
            print("😴 Wellbeing: eyes closed \(String(format: "%.1f", attentionResult.eyesClosedSeconds))s → \(newlyReachedDrowsiness.logName) (openness \(String(format: "%.3f", faceReading.eyeOpenness ?? -1)), usual \(String(format: "%.3f", attentionAnalyzer.openEyeLevel ?? -1)), head pitch \(headPitchText))")
            logCareEvent(tag: .eyesClosed, symbolName: "eye.slash.fill", text: "Eyes closed \(String(format: "%.0f", attentionResult.eyesClosedSeconds)) s (\(newlyReachedDrowsiness.logName))", values: [("seconds", String(format: "%.1f", attentionResult.eyesClosedSeconds)), ("level", newlyReachedDrowsiness.logName)])
            appendDatasetRow(rowKind: "sign", signKind: newlyReachedDrowsiness == .drowsy ? "eyesClosed3s" : (newlyReachedDrowsiness == .microsleep ? "eyesClosed15s" : "eyesClosed60s"), at: faceReading.date)
            // React now, not at the next 5-second tick.
            runCheck()
        }
        logEyeClosureProgress(attentionResult, faceReading: faceReading)
        if attentionResult.newlyDetectedYawn {
            yawnsSinceLastCheck += 1
            print("🥱 Wellbeing: yawn (mouth \(String(format: "%.2f", faceReading.mouthOpenness ?? -1)) for 2 s+)")
            logCareEvent(tag: .yawn, symbolName: "mouth.fill", text: "Yawn")
            appendDatasetRow(rowKind: "sign", signKind: "yawn", at: faceReading.date)
            runCheck()
        }
        // The HUD overlay follows every analysed frame (~8 a second); the eye
        // numbers ~5 times a second.
        guard isDashboardOpen else { return }
        faceTrackingModel.tracking = currentFaceTracking()
        let currentUptime = ProcessInfo.processInfo.systemUptime
        if currentUptime - lastDashboardEyeRefreshUptime >= 0.2 {
            lastDashboardEyeRefreshUptime = currentUptime
            faceTrackingModel.eyeState = currentEyeState()
        }
    }

    /// A body pose (~3 a second): stretches, standing up, walking, sitting
    /// down, and a phone the built-in classifier saw. Logged, counted and
    /// written to the dataset; a stretch also gets a quiet "nice stretch".
    private func handleBodyReading(_ bodyReading: TrollBodyReading) {
        guard isCameraRunning else { return }
        latestBodyReading = bodyReading
        let isInputActive = min(Self.secondsSinceLastKeyboardInput(), Self.secondsSinceLastMouseInput()) < 2
        for bodyMotionEvent in bodyMotionAnalyzer.update(bodyReading, isInputActive: isInputActive) {
            handle(bodyMotionEvent, at: bodyReading.date)
        }
        if let phoneConfidence = bodyReading.phoneConfidence {
            latestPhoneConfidence = (phoneConfidence, bodyReading.date)
            if TrollPhoneEvidence.isPhoneSeen(phoneConfidence: phoneConfidence) {
                // One line per sighting, not one a second.
                let isNewSighting = lastPhoneSeenDate.map { bodyReading.date.timeIntervalSince($0) > TrollPhoneEvidence.secondsPhoneSeenStaysRecent } ?? true
                lastPhoneSeenDate = bodyReading.date
                if isNewSighting {
                    print("📱 Wellbeing: phone seen by the camera (\(Int((phoneConfidence * 100).rounded())) %)")
                    logCareEvent(tag: .phoneSeen, symbolName: "iphone", text: "Phone seen by the camera (\(Int((phoneConfidence * 100).rounded())) % sure)", values: [("confidence", String(format: "%.2f", phoneConfidence))])
                    appendDatasetRow(rowKind: "sign", signKind: "phoneSeen", at: bodyReading.date)
                }
            }
        }
        if isDashboardOpen {
            faceTrackingModel.body = bodyReading.isBodyVisible ? bodyReading : nil
        }
    }

    private func handle(_ bodyMotionEvent: TrollBodyMotionEvent, at eventDate: Date) {
        switch bodyMotionEvent {
        case .stretched(let seconds):
            print("🙆 Wellbeing: stretch — arms up \(String(format: "%.1f", seconds)) s")
            logCareEvent(tag: .stretched, symbolName: "figure.arms.open", text: "Stretch — arms up for \(Int(seconds.rounded())) s", values: [("seconds", String(format: "%.1f", seconds))])
            appendDatasetRow(rowKind: "sign", signKind: "stretch", signSeconds: seconds, at: eventDate)
            if lastStretchNoticeDate.map({ eventDate.timeIntervalSince($0) >= Self.minutesBetweenStretchNotices * 60 }) ?? true {
                lastStretchNoticeDate = eventDate
                showPillNotice?(replyInIndonesian() ? "Peregangan yang bagus" : "Nice stretch")
            }
        case .stoodUp:
            print("🧍 Wellbeing: stood up")
            logCareEvent(tag: .stoodUp, symbolName: "figure.stand", text: "Stood up")
            appendDatasetRow(rowKind: "sign", signKind: "stoodUp", at: eventDate)
        case .satDown(let standingSeconds):
            print("🪑 Wellbeing: sat down after standing \(Int(standingSeconds)) s")
            logCareEvent(tag: .satDown, symbolName: "chair", text: "Sat down after standing \(Int(standingSeconds)) s", values: [("seconds", "\(Int(standingSeconds))")])
        case .walking:
            print("🚶 Wellbeing: walking")
            logCareEvent(tag: .walking, symbolName: "figure.walk", text: "Walking")
        }
    }

    /// Standing now, by a fresh body pose (a stale one says nothing).
    private func isStandingNow(at date: Date) -> Bool {
        guard isCameraRunning, let latestBodyReading,
              date.timeIntervalSince(latestBodyReading.date) <= Self.cameraReadingStaleAfterSeconds else { return false }
        return bodyMotionAnalyzer.isStanding
    }

    /// The phone confidence of the last 30 s, for the dataset and the Camera page.
    private func recentPhoneConfidence(at date: Date) -> Double? {
        guard let latestPhoneConfidence,
              date.timeIntervalSince(latestPhoneConfidence.date) <= TrollPhoneEvidence.secondsPhoneSeenStaysRecent else { return nil }
        return latestPhoneConfidence.confidence
    }

    private func currentFaceTracking() -> TrollFaceTrackingModel.Tracking? {
        guard isCameraRunning, let latestFaceReading, let latestAttentionResult else { return nil }
        func degrees(_ radians: Double?) -> Int? { radians.map { Int(($0 * 180 / .pi).rounded()) } }
        return TrollFaceTrackingModel.Tracking(
            isFaceVisible: latestFaceReading.isFaceVisible,
            faceBoxFromTopLeft: latestFaceReading.faceBoxFromTopLeft,
            landmarkOutlines: latestFaceReading.landmarkOutlines,
            pupilPoints: latestFaceReading.pupilPoints,
            imageAspectRatio: latestFaceReading.imageAspectRatio ?? 16.0 / 9.0,
            headYawDegrees: degrees(latestFaceReading.headYawInRadians),
            headPitchDegrees: degrees(latestFaceReading.headPitchInRadians),
            headRollDegrees: degrees(latestFaceReading.headRollInRadians),
            areEyesOpen: latestAttentionResult.areEyesOpen,
            eyesClosedSeconds: latestAttentionResult.eyesClosedSeconds
        )
    }

    /// Posture, distance and light from the freshest camera frame.
    private func currentWellbeingAssessment(now: Date) -> TrollWellbeingAssessment {
        guard isCameraRunning, let latestFaceReading, let latestAttentionResult,
              now.timeIntervalSince(latestFaceReading.date) <= Self.cameraReadingStaleAfterSeconds else { return .unknown }
        return TrollWellbeingAssessment.assess(
            isFaceVisible: latestFaceReading.isFaceVisible,
            faceBoxHeightFraction: latestFaceReading.faceBoxFromTopLeft.map { Double($0.height) },
            headPose: latestAttentionResult.headPose,
            headRollInRadians: latestFaceReading.headRollInRadians,
            frameBrightness: latestFaceReading.frameBrightness
        )
    }

    private func currentEyeState() -> TrollCareDashboardModel.EyeState? {
        guard isCameraRunning, let latestAttentionResult else { return nil }
        let openEyeLevel = attentionAnalyzer.openEyeLevel
        return TrollCareDashboardModel.EyeState(
            isFaceVisible: latestAttentionResult.isFaceVisible,
            areEyesOpen: latestAttentionResult.areEyesOpen,
            eyeOpenness: latestFaceReading?.eyeOpenness,
            openEyeLevel: openEyeLevel,
            closedBelowOpenness: attentionAnalyzer.closedBelowOpenness,
            eyesClosedSeconds: latestAttentionResult.eyesClosedSeconds,
            blinksPerMinute: latestAttentionResult.blinksPerMinute,
            headPoseText: Self.headPoseDescription(latestAttentionResult.headPose),
            gazeText: latestAttentionResult.gazeDirection.rawValue,
            cameraAttentionScore: attentionAnalyzer.smoothedAttentionScore ?? latestAttentionResult.attentionScore,
            mouthOpenness: latestAttentionResult.mouthOpenness,
            lookingDownSeconds: latestAttentionResult.lookingDownSeconds,
            eyesClosedShareLastMinute: latestAttentionResult.eyesClosedShareLastMinute
        )
    }

    /// The camera runs only while the user wants it AND the screen is unlocked.
    private func updateCameraRunning(isScreenLocked: Bool) {
        let shouldCameraRun = areRemindersEnabled && isCameraEnabled && !isScreenLocked
        if shouldCameraRun, !isCameraRunning, !isCameraStarting {
            isCameraStarting = true
            cameraStatusText = "Starting camera…"
            Task { @MainActor in
                let cameraProblem = await self.presenceCamera.start()
                self.isCameraStarting = false
                if let cameraProblem {
                    print("📷 Presence camera not started: \(cameraProblem)")
                    self.cameraProblemText = cameraProblem
                    self.cameraStatusText = cameraProblem
                    self.isCameraEnabled = false
                    UserDefaults.standard.set(false, forKey: Self.cameraEnabledDefaultsKey)
                } else if self.areRemindersEnabled && self.isCameraEnabled {
                    self.isCameraRunning = true
                    self.isCameraWatching = true
                    self.shouldMentionCameraInNextGreeting = true
                    print("📷 Presence camera on")
                    self.logCareEvent(tag: .cameraOn, symbolName: "eye.fill", text: "Camera on (numbers only, on this Mac)")
                } else {
                    // Switched off while it was starting.
                    self.presenceCamera.stop()
                }
            }
        } else if !shouldCameraRun, isCameraRunning {
            presenceCamera.stop()
            isCameraRunning = false
            isCameraWatching = false
            latestAttentionResult = nil
            latestFaceReading = nil
            faceTrackingModel.tracking = nil
            faceTrackingModel.eyeState = nil
            print("📷 Presence camera off\(isScreenLocked ? " (screen locked)" : "")")
            logCareEvent(tag: .cameraOff, symbolName: "eye.slash", text: "Camera off\(isScreenLocked ? " (screen locked)" : "")")
        }
    }

    // MARK: - Panel and Troll Care window

    /// One care event: shown in the Troll Care window, and written as ONE
    /// tagged line — "time [care:tag] sentence | key=value" — to troll.log
    /// and to today's care-log file, so a person or an AI can read what
    /// happened (legend: TrollCareGlossary).
    private func logCareEvent(tag: TrollCareLogTag, symbolName: String, text: String, values: [(key: String, value: String)] = []) {
        let eventDate = Date()
        careLog.append(TrollCareDashboardModel.CareLogLine(date: eventDate, symbolName: symbolName, text: text))
        if careLog.count > Self.maximumCareLogLines {
            careLog.removeFirst(careLog.count - Self.maximumCareLogLines)
        }
        if isDashboardOpen { dashboardModel.careLog = careLog }

        let taggedLine = TrollCareLogFormat.line(date: eventDate, tag: tag, text: text, values: values + sensorValuesForLog(at: eventDate))
        print("🏷️ \(taggedLine)")
        Self.appendToCareLogFile(taggedLine, date: eventDate)
        if isDashboardOpen { refreshTodayCareCounts(now: eventDate) }
    }

    /// Today's breaks, questions, reminders and signs for the Analysis page,
    /// read back from today's care-log file (it survives a restart).
    private func refreshTodayCareCounts(now: Date) {
        let careLogText = (try? String(contentsOf: Self.careLogFileURL(for: now), encoding: .utf8)) ?? ""
        dashboardModel.todayCareCounts = TrollCareDailyRecap.counts(fromLogLines: careLogText.split(separator: "\n").map(String.init))
    }

    /// The days for the Analysis page's grid. The dataset grows every day,
    /// so it is read off the main thread.
    private func refreshDayHistoryInBackground() {
        let datasetFileURL = Self.careDatasetFileURL
        Task.detached(priority: .utility) { [weak self] in
            let datasetText = (try? String(contentsOf: datasetFileURL, encoding: .utf8)) ?? ""
            let datasetRows = datasetText.split(separator: "\n").compactMap { TrollCareDataset.row(fromJSONLine: String($0)) }
            let historyDays = TrollCareDayHistory.days(fromDatasetRows: datasetRows)
            await MainActor.run {
                self?.dashboardModel.dayHistory = historyDays
            }
        }
    }

    /// The sensors at the moment of an event, as key=value for the log line.
    private func sensorValuesForLog(at date: Date) -> [(key: String, value: String)] {
        var sensorValues: [(key: String, value: String)] = [
            ("focus", "\(latestFocusScores.combinedScore)"),
            ("sitting_min", "\(wellbeingCoach.sittingMinutes(at: date))")
        ]
        guard isCameraRunning, let latestAttentionResult,
              date.timeIntervalSince(latestAttentionResult.date) <= Self.cameraReadingStaleAfterSeconds else {
            sensorValues.append(("face", "camera_off"))
            return sensorValues
        }
        sensorValues.append(("face", latestAttentionResult.isFaceVisible ? "yes" : "no"))
        guard latestAttentionResult.isFaceVisible else { return sensorValues }
        sensorValues.append(("eyes_closed_share", String(format: "%.2f", latestAttentionResult.eyesClosedShareLastMinute)))
        sensorValues.append(("blinks_per_min", "\(Int(latestAttentionResult.blinksPerMinute))"))
        if let estimatedDistanceCentimeters = currentWellbeingAssessment(now: date).estimatedDistanceCentimeters {
            sensorValues.append(("distance_cm", "\(estimatedDistanceCentimeters)"))
        }
        return sensorValues
    }

    static func careLogFileURL(for date: Date) -> URL {
        TrollDailyMemory.memoryDirectoryURL.appendingPathComponent(TrollCareLogFormat.fileName(for: date))
    }

    private static func appendToCareLogFile(_ taggedLine: String, date: Date) {
        guard TrollDailyMemory.isRecordingEnabled, let lineData = (taggedLine + "\n").data(using: .utf8) else { return }
        let careLogFileURL = careLogFileURL(for: date)
        do {
            try FileManager.default.createDirectory(at: TrollDailyMemory.memoryDirectoryURL, withIntermediateDirectories: true)
            if let careLogFileHandle = try? FileHandle(forWritingTo: careLogFileURL) {
                defer { try? careLogFileHandle.close() }
                try careLogFileHandle.seekToEnd()
                try careLogFileHandle.write(contentsOf: lineData)
            } else {
                try lineData.write(to: careLogFileURL, options: .atomic)
            }
        } catch {
            print("⚠️ Wellbeing: could not write the care log (\(error.localizedDescription))")
        }
    }

    /// The last lines of today's care log (from the file, so they survive a restart).
    private func recentCareLogLines(now: Date, limit: Int) -> [String] {
        guard let careLogText = try? String(contentsOf: Self.careLogFileURL(for: now), encoding: .utf8) else { return [] }
        return Array(careLogText.split(separator: "\n").suffix(limit).map(String.init))
    }

    /// What an AI may read about Troll Care (voice tool check_on_user, agent
    /// tool care_status): "now" = the sensors right now, "today" = today's
    /// counts and the tagged log, "rules" = how everything is measured.
    func careReport(detail: String, now: Date = Date()) -> String {
        switch detail.lowercased() {
        case "rules":
            return TrollCareGlossary.text(settings: wellbeingCoach.settings, napMinutes: Self.napMinutes)
        case "today":
            var reportLines = ["TROLL CARE TODAY (\(TrollCareScenarioTally.dayKey(for: now)))"]
            let countTexts = TrollCareScenario.allCases.compactMap { careScenario -> String? in
                let countToday = scenarioTally.count(for: careScenario, at: now)
                return countToday > 0 ? "\(careScenario.title) \(countToday)×" : nil
            }
            reportLines.append("Scenarios that happened today: " + (countTexts.isEmpty ? "none yet" : countTexts.joined(separator: ", ")) + ".")
            if let careLessonsText {
                reportLines.append("What Troll learned from its daily review of how the user reacts:\n" + careLessonsText)
            }
            let recentLines = recentCareLogLines(now: now, limit: 40)
            if recentLines.isEmpty {
                reportLines.append("The care log has no lines for today yet.")
            } else {
                reportLines.append("Care log, newest last (time [care:tag] sentence | numbers; call again with detail \"rules\" for the meaning of tags and numbers):")
                reportLines.append(contentsOf: recentLines)
            }
            return reportLines.joined(separator: "\n")
        default:
            return liveStatusForVoiceModel(now: now)
        }
    }

    private func refreshPanelStatus(at now: Date) {
        if let napEndDate = wellbeingCoach.napEndDate {
            panelStatusText = "Napping · wake-up in \(Self.durationText(seconds: max(0, Int(napEndDate.timeIntervalSince(now)))))"
        } else if wellbeingCoach.isOnBreak {
            panelStatusText = "On a break — welcome back soon"
        } else if let steppedAwaySince = wellbeingCoach.steppedAwaySince {
            panelStatusText = "Away from the desk · \(Self.durationText(seconds: Int(now.timeIntervalSince(steppedAwaySince))))"
        } else {
            panelStatusText = "Sitting \(wellbeingCoach.sittingMinutes(at: now)) min · reminder at \(wellbeingCoach.settings.sittingLimitMinutes)"
        }
        if isCameraRunning {
            let focusText = attentionAnalyzer.smoothedAttentionScore.map { "Eyes \($0)" } ?? "Looking…"
            let eyesText = latestAttentionResult?.isFaceVisible == false ? "no face" : "on this Mac only"
            cameraStatusText = "\(focusText) · \(eyesText)"
        } else if isCameraStarting {
            cameraStatusText = "Starting camera…"
        } else if let cameraProblemText {
            cameraStatusText = cameraProblemText
        } else {
            cameraStatusText = "Off — eyes checked on this Mac only"
        }
    }

    /// Pushes everything the Troll Care window shows (only while it is open).
    private func refreshDashboard(now: Date) {
        guard isDashboardOpen else { return }
        let frontmostWindow = Self.frontmostApplicationAndWindowTitle()
        dashboardModel.areRemindersEnabled = areRemindersEnabled
        dashboardModel.isCameraEnabled = isCameraEnabled
        dashboardModel.isCameraRunning = isCameraRunning
        dashboardModel.cameraStatusText = cameraStatusText
        // Keyboard/mouse numbers are recomputed every second here, so the
        // score and its "x s ago" never disagree (the coach uses 5 s ticks).
        let secondsSinceKeyboard = Self.secondsSinceLastKeyboardInput()
        let secondsSinceMouse = Self.secondsSinceLastMouseInput()
        let freshKeyboardScore = TrollActivityScores.keyboardScore(secondsSinceKeyboardInput: secondsSinceKeyboard)
        let freshMouseScore = TrollActivityScores.mouseScore(secondsSinceMouseInput: secondsSinceMouse)
        dashboardModel.focusScores = TrollCareDashboardModel.FocusScores(
            combinedScore: TrollActivityScores.combinedFocusScore(
                cameraScore: latestFocusScores.cameraScore,
                mouseScore: freshMouseScore,
                keyboardScore: freshKeyboardScore,
                windowScore: latestFocusScores.windowScore
            ),
            cameraScore: latestFocusScores.cameraScore,
            mouseScore: freshMouseScore,
            keyboardScore: freshKeyboardScore,
            windowScore: latestFocusScores.windowScore
        )
        dashboardModel.secondsSinceKeyboard = secondsSinceKeyboard
        dashboardModel.secondsSinceMouse = secondsSinceMouse
        dashboardModel.napEndDate = wellbeingCoach.napEndDate
        dashboardModel.datasetRowCount = datasetRowCount
        dashboardModel.careVoice = Self.careVoice
        dashboardModel.napMinutes = Self.napMinutes
        dashboardModel.yawnsInTenMinutes = wellbeingCoach.yawnCount(at: now)
        dashboardModel.lookingDownEpisodesInFifteenMinutes = wellbeingCoach.lookingDownEpisodeCount(at: now)
        dashboardModel.frontmostApplicationName = frontmostWindow?.applicationName ?? "—"
        dashboardModel.frontmostWindowTitle = frontmostWindow?.windowTitle ?? ""
        dashboardModel.mouseDisplayName = Self.displayNameUnderMouse()
        dashboardModel.isOnBreak = wellbeingCoach.isOnBreak
        dashboardModel.steppedAwaySince = wellbeingCoach.steppedAwaySince
        dashboardModel.sittingMinutes = wellbeingCoach.sittingMinutes(at: now)
        dashboardModel.sittingLimitMinutes = wellbeingCoach.settings.sittingLimitMinutes
        dashboardModel.drowsyEpisodesInTenMinutes = wellbeingCoach.drowsyEpisodeCount(at: now)
        dashboardModel.learnedLimitNote = learnedLimitNote.map { _ in "Learned from your answers: breaks at \(wellbeingCoach.settings.sittingLimitMinutes) min" }
        dashboardModel.reactionSummary = TrollCareLearning.reactionSummary(history: careHistory, now: now)
        dashboardModel.recentWork = appTimeTracker.timeSpent(since: now.addingTimeInterval(-Self.recentWorkWindowInSeconds), until: now)
        dashboardModel.focusTimeline = focusTimeline.filter { now.timeIntervalSince($0.date) <= 30 * 60 }
        dashboardModel.careLog = careLog
        dashboardModel.wellbeingAssessment = currentWellbeingAssessment(now: now)
        dashboardModel.nextBreakReminderDate = wellbeingCoach.nextSittingReminderDate()
        dashboardModel.sittingSeconds = wellbeingCoach.sittingSeconds(at: now)
        dashboardModel.isBreakReminderPaused = wellbeingCoach.isSittingReminderPaused
        dashboardModel.careStateTitle = careStateTracker.state.title
        dashboardModel.careStateIconName = careStateTracker.state.systemIconName
        dashboardModel.careStateMinutes = careStateTracker.minutesInState(at: now)
        dashboardModel.isSelfReviewEnabled = isSelfReviewEnabled
        dashboardModel.isEdgeBarEnabled = isEdgeBarEnabled
        dashboardModel.isSoundListeningEnabled = isSoundListeningEnabled
        dashboardModel.soundLanes = isSoundListeningEnabled ? soundTimeline.lanes(now: now, minutes: 30, columns: 30) : [:]
        dashboardModel.soundNowTitle = latestSoundSignals.currentKind?.title
        dashboardModel.windowSwitching = latestWindowSwitching
        dashboardModel.stuckDegree = latestStuckDegree
        if let usualStart = dayRhythm.usualFirstActiveMinute(now: now), let usualStop = dayRhythm.usualLastActiveMinute(now: now) {
            dashboardModel.dayRhythmText = "\(TrollDayRhythm.clockText(minute: usualStart)) – \(TrollDayRhythm.clockText(minute: usualStop))"
        } else {
            dashboardModel.dayRhythmText = nil
        }
        dashboardModel.lateNightStartText = TrollDayRhythm.clockText(minute: wellbeingCoach.settings.lateNightStartMinute)
        dashboardModel.careLessonTexts = careLessons.lessons.suffix(4).map(\.text)
        dashboardModel.careAdjustmentTexts = careLessons.appliedAdjustments.suffix(3).map(TrollCareSelfReview.describe)
        if now.timeIntervalSince(lastDashboardHistoryRefreshDate) >= Self.dashboardHistoryRefreshSeconds {
            lastDashboardHistoryRefreshDate = now
            refreshTodayCareCounts(now: now)
            refreshDayHistoryInBackground()
        }
        dashboardModel.screenGazeMinutes = wellbeingCoach.screenGazeMinutes(at: now)
        dashboardModel.eyeRestMinutes = wellbeingCoach.settings.eyeRestMinutes
        dashboardModel.isEyeRestEnabled = wellbeingCoach.isEnabled(.eyeRest)
        dashboardModel.scenarioRows = TrollCareScenario.allCases.map { careScenario in
            TrollCareDashboardModel.ScenarioRow(
                scenario: careScenario,
                ruleText: careScenario.ruleText(settings: wellbeingCoach.settings, napMinutes: Self.napMinutes),
                isEnabled: wellbeingCoach.isEnabled(careScenario),
                isAvailable: (!careScenario.needsCamera || isCameraRunning) && (!careScenario.needsMicrophone || isSoundListeningEnabled),
                countToday: scenarioTally.count(for: careScenario, at: now),
                lastTimeText: scenarioTally.lastDate(for: careScenario, at: now)?.formatted(date: .omitted, time: .shortened)
            )
        }
        let batteryStatus = Self.batteryStatus()
        dashboardModel.batteryPercent = batteryStatus?.percent
        dashboardModel.isBatteryCharging = batteryStatus?.isCharging ?? false
        dashboardModel.isOnline = isOnline
        dashboardModel.usesWiFi = usesWiFi
        faceTrackingModel.eyeState = currentEyeState()
        dashboardModel.bodyStateText = currentBodyStateText(now: now)
        dashboardModel.phoneText = recentPhoneConfidence(at: now).map { "\(Int(($0 * 100).rounded())) %" } ?? (isCameraRunning ? "not seen" : "—")
        if !isCameraRunning {
            faceTrackingModel.tracking = nil
            faceTrackingModel.body = nil
        }
    }

    /// What the body pose says right now, for the Camera page.
    private func currentBodyStateText(now: Date) -> String {
        guard isCameraRunning else { return "—" }
        guard let latestBodyReading, latestBodyReading.isBodyVisible,
              now.timeIntervalSince(latestBodyReading.date) <= Self.cameraReadingStaleAfterSeconds else { return "not in view" }
        if bodyMotionAnalyzer.areArmsRaisedNow { return "arms up" }
        return bodyMotionAnalyzer.isStanding ? "standing" : "seated"
    }

    /// Battery of this Mac (nil on a desktop Mac without one).
    static func batteryStatus() -> (percent: Int, isCharging: Bool)? {
        guard let powerSourcesInfo = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let powerSources = IOPSCopyPowerSourcesList(powerSourcesInfo)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for powerSource in powerSources {
            guard let sourceDescription = IOPSGetPowerSourceDescription(powerSourcesInfo, powerSource)?.takeUnretainedValue() as? [String: Any],
                  let currentCapacity = sourceDescription[kIOPSCurrentCapacityKey] as? Int,
                  let maximumCapacity = sourceDescription[kIOPSMaxCapacityKey] as? Int,
                  maximumCapacity > 0 else { continue }
            return (currentCapacity * 100 / maximumCapacity, (sourceDescription[kIOPSIsChargingKey] as? Bool) ?? false)
        }
        return nil
    }

    /// While the Troll Care window is open, keyboard/mouse/window numbers
    /// update every second (the coach itself still checks every 5 s).
    func dashboardDidOpen() {
        // A sharper picture for the large camera view, and the network state
        // for the status corner.
        presenceCamera.setLargePreview(true)
        if !isNetworkPathMonitorStarted {
            isNetworkPathMonitorStarted = true
            networkPathMonitor.pathUpdateHandler = { [weak self] networkPath in
                let isPathOnline = networkPath.status == .satisfied
                let isPathWiFi = networkPath.usesInterfaceType(.wifi)
                Task { @MainActor in
                    self?.isOnline = isPathOnline
                    self?.usesWiFi = isPathWiFi
                }
            }
            networkPathMonitor.start(queue: DispatchQueue(label: "org.example.Troll.network-path"))
        }
        isDashboardOpen = true
        // Read today's counts and the days grid on the first refresh.
        lastDashboardHistoryRefreshDate = .distantPast
        dashboardRefreshTimer?.invalidate()
        dashboardRefreshTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshDashboard(now: Date())
            }
        }
    }

    func dashboardDidClose() {
        isDashboardOpen = false
        dashboardRefreshTimer?.invalidate()
        dashboardRefreshTimer = nil
        presenceCamera.setLargePreview(false)
        faceTrackingModel.tracking = nil
        faceTrackingModel.body = nil
    }

    // MARK: - Mac signals

    static func secondsSinceLastKeyboardInput() -> TimeInterval {
        [CGEventType.keyDown, .flagsChanged]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
            .min() ?? 0
    }

    static func secondsSinceLastMouseInput() -> TimeInterval {
        [CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .rightMouseDragged, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
            .min() ?? 0
    }

    static func isScreenLocked() -> Bool {
        guard let sessionInfo = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return sessionInfo["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    static func displayNameUnderMouse() -> String {
        let mouseLocation = NSEvent.mouseLocation
        let orderedScreens = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
        guard let screenIndex = orderedScreens.firstIndex(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) else { return "—" }
        return "Screen \(screenIndex + 1) · \(orderedScreens[screenIndex].localizedName)"
    }

    /// Frontmost app and its focused window title (needs Accessibility;
    /// without it the title is empty). A 0.25 s limit keeps a hung app
    /// from freezing Troll.
    static func frontmostApplicationAndWindowTitle() -> (applicationName: String, windowTitle: String, bundleIdentifier: String?)? {
        guard let frontmostApplication = NSWorkspace.shared.frontmostApplication else { return nil }
        let applicationElement = AXUIElementCreateApplication(frontmostApplication.processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, 0.25)
        var windowTitle = ""
        var focusedWindowValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(applicationElement, kAXFocusedWindowAttribute as CFString, &focusedWindowValue) == .success,
           let focusedWindowValue,
           CFGetTypeID(focusedWindowValue) == AXUIElementGetTypeID() {
            let focusedWindowElement = focusedWindowValue as! AXUIElement
            var windowTitleValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(focusedWindowElement, kAXTitleAttribute as CFString, &windowTitleValue) == .success {
                windowTitle = windowTitleValue as? String ?? ""
            }
        }
        return (
            frontmostApplication.localizedName ?? frontmostApplication.bundleIdentifier ?? "Unknown app",
            windowTitle,
            frontmostApplication.bundleIdentifier
        )
    }
}

private extension String {
    /// nil instead of an empty text, so "nothing to say" stays nil.
    var nilIfEmptyText: String? { isEmpty ? nil : self }
}
