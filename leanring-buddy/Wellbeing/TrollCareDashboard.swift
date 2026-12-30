//
//  TrollCareDashboard.swift
//  leanring-buddy
//
//  The Troll Care window, laid out like the user's reference (Wispr Flow,
//  2026-11-16): a frosted sidebar with the pages, and the page on one sheet
//  beside it. Home, Analysis and Settings are light pages with flat cards —
//  big numbers, bars, a grid of days (TrollCarePageComponents.swift). The
//  Camera page stays the dark heads-up display the user chose earlier: the
//  live camera, real face tracking drawn over it, glass panels around it
//  (TrollCareHUDComponents.swift).
//
//  Nothing here is mock data. Every number comes from TrollWellbeingMonitor
//  (which pushes it only while this window is open); where something is not
//  measured (camera off, no face, no data yet) the page shows "—" or says so.
//
//  Opened from the menu-bar panel ("Open Troll Care") or by voice
//  ("show my focus").
//

import AppKit
import AVFoundation
import Charts
import Combine
import SwiftUI

// MARK: - Data

@MainActor
final class TrollCareDashboardModel: ObservableObject {
    struct FocusScores: Equatable {
        let combinedScore: Int
        let cameraScore: Int?
        let mouseScore: Int
        let keyboardScore: Int
        let windowScore: Int

        static let empty = FocusScores(combinedScore: 0, cameraScore: nil, mouseScore: 0, keyboardScore: 0, windowScore: 100)
    }

    struct FocusPoint: Identifiable, Equatable {
        let date: Date
        let combinedScore: Int
        let cameraScore: Int?
        /// Mean of the keyboard and mouse scores at that moment.
        let inputActivityScore: Int
        var id: Date { date }
    }

    /// One line of the scenario list in Settings.
    struct ScenarioRow: Identifiable, Equatable {
        let scenario: TrollCareScenario
        let ruleText: String
        let isEnabled: Bool
        /// False = only the camera can notice it and the camera is off.
        let isAvailable: Bool
        let countToday: Int
        let lastTimeText: String?
        var id: String { scenario.rawValue }
    }

    struct CareLogLine: Identifiable, Equatable {
        let id = UUID()
        let date: Date
        let symbolName: String
        let text: String
    }

    struct EyeState: Equatable {
        let isFaceVisible: Bool
        let areEyesOpen: Bool
        let eyeOpenness: Double?
        let openEyeLevel: Double?
        let closedBelowOpenness: Double?
        let eyesClosedSeconds: TimeInterval
        let blinksPerMinute: Double
        let headPoseText: String
        let gazeText: String
        let cameraAttentionScore: Int
        let mouthOpenness: Double?
        let lookingDownSeconds: TimeInterval
        let eyesClosedShareLastMinute: Double
    }

    @Published var areRemindersEnabled = true
    @Published var isCameraEnabled = false
    @Published var isCameraRunning = false
    @Published var cameraStatusText = ""
    @Published var focusScores = FocusScores.empty
    @Published var secondsSinceKeyboard: TimeInterval = 0
    @Published var secondsSinceMouse: TimeInterval = 0
    @Published var frontmostApplicationName = "—"
    @Published var frontmostWindowTitle = ""
    @Published var mouseDisplayName = "—"
    @Published var isOnBreak = false
    @Published var steppedAwaySince: Date?
    @Published var napEndDate: Date?
    @Published var napMinutes = 5
    @Published var datasetRowCount = 0
    @Published var careVoice = TrollCareVoice.gemini
    @Published var yawnsInTenMinutes = 0
    @Published var lookingDownEpisodesInFifteenMinutes = 0
    @Published var sittingMinutes = 0
    @Published var sittingLimitMinutes = 30
    @Published var drowsyEpisodesInTenMinutes = 0
    @Published var learnedLimitNote: String?
    @Published var reactionSummary: String?
    @Published var recentWork: [TrollAppTimeTracker.TimeSpent] = []
    @Published var focusTimeline: [FocusPoint] = []
    @Published var careLog: [CareLogLine] = []
    @Published var wellbeingAssessment = TrollWellbeingAssessment.unknown
    @Published var nextBreakReminderDate: Date?
    @Published var sittingSeconds: TimeInterval = 0
    @Published var isBreakReminderPaused = false
    /// What Troll understands the user to be doing right now.
    @Published var careStateTitle = TrollCareState.notWatching.title
    @Published var careStateIconName = TrollCareState.notWatching.systemIconName
    @Published var careStateMinutes = 0
    /// Self-review: what Troll learned about caring for this user.
    @Published var isSelfReviewEnabled = true
    @Published var isEdgeBarEnabled = true
    /// Sounds (types only): the last 30 minutes as lanes, newest on the right.
    @Published var isSoundListeningEnabled = false
    @Published var soundLanes: [TrollSoundKind: [Double]] = [:]
    @Published var soundNowTitle: String?
    /// Window patterns of the last 10 minutes and "stuck".
    @Published var windowSwitching = TrollWindowSwitching.none
    @Published var stuckDegree: Double = 0
    /// "09:00 – 22:30", nil until learned; and when late night starts.
    @Published var dayRhythmText: String?
    @Published var lateNightStartText = "22:00"
    @Published var careLessonTexts: [String] = []
    @Published var careAdjustmentTexts: [String] = []
    /// Today from the tagged care log: breaks, questions, reminders, signs.
    @Published var todayCareCounts = TrollCareDailyRecap.Counts()
    /// Every day with data, oldest first (from the dataset — numbers only).
    @Published var dayHistory: [TrollCareDayHistory.Day] = []
    /// Camera body pose right now: "seated", "standing", "arms up", "not in view", "—".
    @Published var bodyStateText = "—"
    /// The built-in classifier's "phone" confidence of the last 30 s ("62 %"), "not seen" or "—".
    @Published var phoneText = "—"
    @Published var scenarioRows: [ScenarioRow] = []
    /// A short message about the scenario list ("Troll is busy…"), nil = none.
    @Published var scenarioNotice: String?
    /// 20-20-20: minutes the eyes have been on the screen, and the limit.
    @Published var screenGazeMinutes = 0
    @Published var eyeRestMinutes = 20
    @Published var isEyeRestEnabled = true
    @Published var batteryPercent: Int?
    @Published var isBatteryCharging = false
    @Published var isOnline = true
    @Published var usesWiFi = false
}

/// What the overlay draws over the camera, refreshed with every analysed
/// frame (~8 a second) — kept apart from the panels' model so those do not
/// redraw that often.
@MainActor
final class TrollFaceTrackingModel: ObservableObject {
    struct Tracking: Equatable {
        let isFaceVisible: Bool
        let faceBoxFromTopLeft: CGRect?
        let landmarkOutlines: [TrollFaceOutline]
        let pupilPoints: [CGPoint]
        let imageAspectRatio: Double
        let headYawDegrees: Int?
        let headPitchDegrees: Int?
        let headRollDegrees: Int?
        let areEyesOpen: Bool
        let eyesClosedSeconds: TimeInterval
    }

    @Published var tracking: Tracking?
    @Published var eyeState: TrollCareDashboardModel.EyeState?
    /// The body pose drawn over the camera (~3 a second), nil = no body seen.
    @Published var body: TrollBodyReading?
}

/// What the HUD's controls do — filled in by the window controller.
struct TrollCareActions {
    var setSittingLimitMinutes: (Int) -> Void = { _ in }
    var setNapMinutes: (Int) -> Void = { _ in }
    var setCareVoice: (TrollCareVoice) -> Void = { _ in }
    var setCameraEnabled: (Bool) -> Void = { _ in }
    var setRemindersEnabled: (Bool) -> Void = { _ in }
    var setBreakReminderPaused: (Bool) -> Void = { _ in }
    var setScenarioEnabled: (TrollCareScenario, Bool) -> Void = { _, _ in }
    var rehearseScenario: (TrollCareScenario) -> Void = { _ in }
    var setSelfReviewEnabled: (Bool) -> Void = { _ in }
    var setEdgeBarEnabled: (Bool) -> Void = { _ in }
    var setSoundListeningEnabled: (Bool) -> Void = { _ in }
    var forgetCareLessons: () -> Void = {}
}

// MARK: - Window

@MainActor
final class TrollCareWindowController: NSObject, NSWindowDelegate {
    static let shared = TrollCareWindowController()
    private var careWindow: NSWindow?

    func show() {
        let wellbeingMonitor = TrollWellbeingMonitor.shared
        if careWindow == nil {
            let dashboardView = TrollCareDashboardView(
                dashboardModel: wellbeingMonitor.dashboardModel,
                faceTrackingModel: wellbeingMonitor.faceTrackingModel,
                isCameraPreviewMirrored: true,
                actions: TrollCareActions(
                    setSittingLimitMinutes: { wellbeingMonitor.setSittingLimitMinutes($0) },
                    setNapMinutes: { wellbeingMonitor.setNapMinutes($0) },
                    setCareVoice: { wellbeingMonitor.setCareVoice($0) },
                    setCameraEnabled: { wellbeingMonitor.setCameraEnabled($0) },
                    setRemindersEnabled: { wellbeingMonitor.setRemindersEnabled($0) },
                    setBreakReminderPaused: { wellbeingMonitor.setBreakReminderPaused($0) },
                    setScenarioEnabled: { wellbeingMonitor.setScenarioEnabled($0, $1) },
                    rehearseScenario: { wellbeingMonitor.rehearseScenario($0) },
                    setSelfReviewEnabled: { wellbeingMonitor.setSelfReviewEnabled($0) },
                    setEdgeBarEnabled: { wellbeingMonitor.setEdgeBarEnabled($0) },
                    setSoundListeningEnabled: { wellbeingMonitor.setSoundListeningEnabled($0) },
                    forgetCareLessons: { wellbeingMonitor.forgetCareLessons() }
                ),
                cameraPreview: { TrollCameraPreviewView(captureSession: wellbeingMonitor.cameraPreviewSession) }
            )
            // Immersive: most of the screen, and macOS full screen is allowed.
            let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            // Never below the window's minimum width (a 1280-pixel screen gives 94 % = 1203).
            let windowSize = NSSize(width: min(1520, max(1240, screenFrame.width * 0.94)), height: min(940, screenFrame.height * 0.94))
            let newCareWindow = NSWindow(
                contentRect: NSRect(origin: .zero, size: windowSize),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            newCareWindow.title = "Troll Care"
            newCareWindow.titleVisibility = .hidden
            newCareWindow.titlebarAppearsTransparent = true
            newCareWindow.isReleasedWhenClosed = false
            newCareWindow.backgroundColor = NSColor(TrollCarePage.sheet)
            newCareWindow.collectionBehavior.insert(.fullScreenPrimary)
            // Sidebar + the Camera page's two HUD columns still fit.
            newCareWindow.minSize = NSSize(width: 1240, height: 740)
            newCareWindow.contentView = NSHostingView(rootView: dashboardView)
            newCareWindow.delegate = self
            newCareWindow.center()
            careWindow = newCareWindow
        }
        wellbeingMonitor.dashboardDidOpen()
        careWindow?.makeKeyAndOrderFront(nil)
        // Troll is a menu-bar app: without this the window opens behind others.
        NSApp.activate(ignoringOtherApps: true)
        print("📊 Troll Care window opened")
    }

    func windowDidMiniaturize(_ notification: Notification) {
        TrollWellbeingMonitor.shared.isCareWindowMinimised = true
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        TrollWellbeingMonitor.shared.isCareWindowMinimised = false
    }

    func windowWillClose(_ notification: Notification) {
        TrollWellbeingMonitor.shared.isCareWindowMinimised = false
        TrollWellbeingMonitor.shared.dashboardDidClose()
        print("📊 Troll Care window closed")
    }
}

/// Live camera picture, filling its view and mirrored like a mirror (the
/// overlay's coordinates assume exactly that). Shown only in this window.
struct TrollCameraPreviewView: NSViewRepresentable {
    let captureSession: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let previewHostView = NSView()
        let hostLayer = CALayer()
        hostLayer.backgroundColor = NSColor.black.cgColor
        previewHostView.layer = hostLayer
        previewHostView.wantsLayer = true

        let cameraPreviewLayer = AVCaptureVideoPreviewLayer(session: captureSession)
        cameraPreviewLayer.videoGravity = .resizeAspectFill
        cameraPreviewLayer.frame = hostLayer.bounds
        cameraPreviewLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        if let previewConnection = cameraPreviewLayer.connection, previewConnection.isVideoMirroringSupported {
            previewConnection.automaticallyAdjustsVideoMirroring = false
            previewConnection.isVideoMirrored = true
        } else {
            // No mirroring from the camera: flip the layer instead.
            cameraPreviewLayer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
        }
        hostLayer.addSublayer(cameraPreviewLayer)
        return previewHostView
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - The window's content

struct TrollCareDashboardView<CameraPreview: View>: View {
    @ObservedObject var dashboardModel: TrollCareDashboardModel
    let faceTrackingModel: TrollFaceTrackingModel
    let isCameraPreviewMirrored: Bool
    let actions: TrollCareActions
    let cameraPreview: () -> CameraPreview
    @State private var selectedTab: TrollCareTab

    init(
        dashboardModel: TrollCareDashboardModel,
        faceTrackingModel: TrollFaceTrackingModel,
        isCameraPreviewMirrored: Bool,
        actions: TrollCareActions,
        initialTab: TrollCareTab = .home,
        @ViewBuilder cameraPreview: @escaping () -> CameraPreview
    ) {
        self.dashboardModel = dashboardModel
        self.faceTrackingModel = faceTrackingModel
        self.isCameraPreviewMirrored = isCameraPreviewMirrored
        self.actions = actions
        self.cameraPreview = cameraPreview
        _selectedTab = State(initialValue: initialTab)
    }

    /// The Camera page's HUD columns.
    private let leftColumnWidth: CGFloat = 380
    private let rightColumnWidth: CGFloat = 322
    /// On very wide windows the light pages stop growing, so lines stay readable.
    private let lightPageMaximumWidth: CGFloat = 1180
    /// The narrow right-hand column of Home and Settings.
    private let sideCardWidth: CGFloat = 360
    /// Where the sound lanes start (icon + name in front of them).
    private let soundLaneLabelWidth: CGFloat = 150

    private var isCameraPage: Bool { selectedTab == .camera }

    var body: some View {
        HStack(spacing: 0) {
            TrollCareSidebar(
                selectedTab: $selectedTab,
                careStateTitle: dashboardModel.careStateTitle,
                careStateIconName: dashboardModel.careStateIconName,
                careStateMinutes: dashboardModel.careStateMinutes,
                isDark: isCameraPage
            )
            pageSheet
                .padding(.top, 10)
                .padding(.trailing, 10)
                .padding(.bottom, 10)
        }
        .background(TrollWindowFrostedBackground())
        .background(TrollWindowAppearance(isDark: isCameraPage))
        .environment(\.colorScheme, isCameraPage ? .dark : .light)
        .frame(minWidth: 1240, minHeight: 740)
        .ignoresSafeArea()
    }

    /// The page, on one rounded sheet beside the sidebar.
    private var pageSheet: some View {
        let sheetShape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return ZStack {
            if isCameraPage {
                cameraPage
            } else {
                lightPage
            }
        }
        .clipShape(sheetShape)
        .overlay(sheetShape.strokeBorder(isCameraPage ? Color.white.opacity(0.10) : TrollCarePage.hairline, lineWidth: 1))
    }

    // MARK: - Camera page (the dark HUD, unchanged)

    private var cameraPage: some View {
        ZStack {
            TrollHUD.background
            cameraLayer
            vignetteLayer
            TrollFaceTrackingOverlay(
                faceTrackingModel: faceTrackingModel,
                isMirrored: isCameraPreviewMirrored,
                isCameraRunning: dashboardModel.isCameraRunning
            )
            cameraHUDLayout
        }
    }

    @ViewBuilder
    private var cameraLayer: some View {
        if dashboardModel.isCameraRunning {
            cameraPreview()
        } else {
            // Camera off: the plain dark background, no picture.
            TrollHUD.background
        }
    }

    /// Darkens the edges a little: the status and the battery sit straight on
    /// the picture. Kept light so the glass panels have a picture to show.
    private var vignetteLayer: some View {
        ZStack {
            RadialGradient(
                colors: [Color.clear, TrollHUD.background.opacity(0.20), TrollHUD.background.opacity(0.60)],
                center: .center,
                startRadius: 260,
                endRadius: 900
            )
            LinearGradient(
                colors: [TrollHUD.background.opacity(0.62), Color.clear, Color.clear, TrollHUD.background.opacity(0.50)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .allowsHitTesting(false)
    }

    private var cameraHUDLayout: some View {
        VStack(spacing: 0) {
            TrollHUDTopBar(
                batteryPercent: dashboardModel.batteryPercent,
                isBatteryCharging: dashboardModel.isBatteryCharging,
                isOnline: dashboardModel.isOnline,
                usesWiFi: dashboardModel.usesWiFi,
                careStateTitle: dashboardModel.careStateTitle,
                careStateIconName: dashboardModel.careStateIconName,
                careStateMinutes: dashboardModel.careStateMinutes
            )
            .padding(.top, 24)
            .padding(.horizontal, 30)

            HStack(alignment: .top, spacing: 0) {
                TrollCareEyesPanel(faceTrackingModel: faceTrackingModel, dashboardModel: dashboardModel)
                    .frame(width: leftColumnWidth)
                Spacer(minLength: 12)
                if !dashboardModel.isCameraRunning {
                    cameraOffCard
                        .padding(.top, 150)
                }
                Spacer(minLength: 12)
                VStack(spacing: 14) {
                    breakReminderPanel
                    wellbeingPanel
                }
                .frame(width: rightColumnWidth)
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)

            Spacer(minLength: 12)

            bottomRow
                .padding(.horizontal, 24)
                .padding(.bottom, 22)
        }
    }

    private var cameraOffCard: some View {
        VStack(spacing: 12) {
            Image(systemName: "eye.slash")
                .font(.system(size: 30, weight: .light))
                .foregroundColor(TrollHUD.textSecondary)
            Text(dashboardModel.cameraStatusText.isEmpty ? "Camera is off" : dashboardModel.cameraStatusText)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(TrollHUD.textPrimary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("Turn it on to let Troll see when your eyes close.\nThe picture stays on this Mac.")
                .font(.system(size: 12))
                .foregroundColor(TrollHUD.textSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button(action: { actions.setCameraEnabled(true) }) {
                Text("Turn on camera")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(TrollHUD.textPrimary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .trollGlass(cornerRadius: 18, isSelected: true)
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .disabled(!dashboardModel.areRemindersEnabled)
        }
        .padding(26)
        // Narrow windows: the card gives way instead of covering the columns.
        .frame(maxWidth: 330)
        .trollGlass()
    }

    /// What the break timer shows: text, ring progress and caption.
    private var breakTimerState: (timeText: String, caption: String, progress: Double) {
        let sittingLimitSeconds = Double(dashboardModel.sittingLimitMinutes) * 60
        guard dashboardModel.areRemindersEnabled else { return ("Off", "Reminders are off", 0) }
        if let napEndDate = dashboardModel.napEndDate {
            return (clockText(seconds: napEndDate.timeIntervalSince(Date())), "Napping — Troll will wake you", 1)
        }
        if dashboardModel.isOnBreak { return ("Break", "On a break — welcome back soon", 0) }
        if let steppedAwaySince = dashboardModel.steppedAwaySince {
            return (clockText(seconds: Date().timeIntervalSince(steppedAwaySince)), "Away from the desk", 0)
        }
        if dashboardModel.isBreakReminderPaused { return ("Paused", "Break every \(dashboardModel.sittingLimitMinutes) min", 0) }
        guard let nextBreakReminderDate = dashboardModel.nextBreakReminderDate else {
            return ("Quiet", "Troll waits for a real break", 1)
        }
        let secondsLeft = max(0, nextBreakReminderDate.timeIntervalSince(Date()))
        let progress = sittingLimitSeconds > 0 ? 1 - min(1, secondsLeft / sittingLimitSeconds) : 0
        return (secondsLeft <= 0 ? "Now" : clockText(seconds: secondsLeft), "Break every \(dashboardModel.sittingLimitMinutes) min", progress)
    }

    private func clockText(seconds: TimeInterval) -> String {
        let wholeSeconds = max(0, Int(seconds))
        return "\(wholeSeconds / 60):\(String(format: "%02d", wholeSeconds % 60))"
    }

    private var breakReminderPanel: some View {
        let timerState = breakTimerState
        return TrollHUDPanel {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "cup.and.saucer")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundColor(TrollHUD.textPrimary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Break Reminder")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(TrollHUD.textPrimary)
                    Text(timerState.caption)
                        .font(.system(size: 12))
                        .foregroundColor(TrollHUD.textSecondary)
                        .lineLimit(1)
                }
            }
            HStack(spacing: 14) {
                TrollHUDRing(progress: timerState.progress, color: TrollHUD.accent, lineWidth: 5)
                    .frame(width: 44, height: 44)
                Text(timerState.timeText)
                    .font(.system(size: 30, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(TrollHUD.textPrimary)
                Spacer(minLength: 6)
                Button(action: { actions.setBreakReminderPaused(!dashboardModel.isBreakReminderPaused) }) {
                    Image(systemName: dashboardModel.isBreakReminderPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(TrollHUD.textPrimary)
                        .frame(width: 46, height: 46)
                        .background(Circle().fill(TrollHUD.accent.opacity(0.28)))
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.30), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .disabled(!dashboardModel.areRemindersEnabled)
                .help(dashboardModel.isBreakReminderPaused ? "Resume break reminders" : "Pause break reminders")
                .accessibilityLabel(dashboardModel.isBreakReminderPaused ? "Resume break reminders" : "Pause break reminders")
            }
        }
    }

    private var wellbeingPanel: some View {
        let wellbeingAssessment = dashboardModel.wellbeingAssessment
        return TrollHUDPanel(title: "Wellbeing", systemIconName: "heart") {
            TrollHUDStatusRow(systemIconName: "figure.seated.side", title: "Posture", valueText: wellbeingAssessment.postureText, careLevel: wellbeingAssessment.postureLevel)
                .help("From your head angle and how close you are — the camera cannot see your back.")
            TrollHUDStatusRow(systemIconName: "viewfinder", title: "Distance", valueText: wellbeingAssessment.distanceText, careLevel: wellbeingAssessment.distanceLevel)
                .help("Estimated from the size of your face in the picture (about ±25 %).")
            TrollHUDStatusRow(systemIconName: "sun.max", title: "Light", valueText: wellbeingAssessment.lightText, careLevel: wellbeingAssessment.lightLevel)
                .help("Brightness of the camera picture.")
            TrollHUDStatusRow(systemIconName: "eyes", title: "Eye rest", valueText: eyeRestStatus.text, careLevel: eyeRestStatus.level)
                .help("20-20-20: after \(dashboardModel.eyeRestMinutes) minutes on the screen, look at something far away for 20 seconds. Counted while your face is towards the screen.")
            if !dashboardModel.isCameraRunning {
                Text("Needs the camera.")
                    .font(.system(size: 11))
                    .foregroundColor(TrollHUD.textTertiary)
            }
        }
    }

    /// When the next "look far away" sentence comes.
    private var eyeRestStatus: (text: String, level: TrollCareLevel) {
        guard dashboardModel.isCameraRunning else { return ("—", .unknown) }
        guard dashboardModel.isEyeRestEnabled else { return ("Off", .unknown) }
        let minutesLeft = dashboardModel.eyeRestMinutes - dashboardModel.screenGazeMinutes
        if minutesLeft <= 0 { return ("Look away now", .warning) }
        return ("in \(minutesLeft) min", minutesLeft <= 3 ? .warning : .good)
    }

    private var bottomRow: some View {
        HStack(alignment: .bottom, spacing: 12) {
            focusTrendCapsule
                .frame(width: 236)
            Spacer(minLength: 0)
            activityCapsule
                .frame(width: 236)
        }
    }

    private var focusTrendCapsule: some View {
        let focusTrendPercent = TrollFocusTrend.percentChange(
            scoresWithDates: dashboardModel.focusTimeline.map { ($0.date, $0.combinedScore) },
            now: Date()
        )
        // Greys only: the arrow shows the direction; a dip in focus is not an alarm.
        let trendColor = TrollHUD.textPrimary
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Focus Score")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(TrollHUD.textPrimary)
                Spacer(minLength: 4)
                if let focusTrendPercent {
                    HStack(spacing: 3) {
                        Image(systemName: focusTrendPercent >= 0 ? "arrow.up" : "arrow.down")
                            .font(.system(size: 10, weight: .bold))
                        Text("\(focusTrendPercent >= 0 ? "+" : "")\(focusTrendPercent)%")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                    }
                    .foregroundColor(trendColor)
                    .help("Last 5 minutes compared with the 5 minutes before")
                } else {
                    Text("—")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(TrollHUD.textTertiary)
                        .help("Needs 10 minutes of data")
                }
            }
            TrollHUDSparkline(scores: dashboardModel.focusTimeline.suffix(40).map(\.combinedScore))
                .stroke(TrollHUD.accent, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                .shadow(color: TrollHUD.accent.opacity(0.7), radius: 4)
                .frame(height: 22)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .trollGlass(cornerRadius: 22)
    }

    private var activityCapsule: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Activity")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(TrollHUD.textPrimary)
                Spacer()
                Text("keyboard + mouse")
                    .font(.system(size: 10))
                    .foregroundColor(TrollHUD.textTertiary)
            }
            TrollHUDActivityBars(activityScores: Array(dashboardModel.focusTimeline.suffix(26).map(\.inputActivityScore)))
                .frame(height: 22)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .trollGlass(cornerRadius: 22)
    }

    // MARK: - Light pages (Home, Analysis, Settings)

    private var lightPage: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 16) {
                switch selectedTab {
                case .home:
                    homePage
                case .analysis:
                    analysisPage
                case .settings:
                    settingsPage
                case .camera:
                    EmptyView()
                }
            }
            .padding(.horizontal, 32)
            .padding(.top, 30)
            .padding(.bottom, 32)
            .frame(maxWidth: lightPageMaximumWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(TrollCarePage.sheet)
        // Every page starts at its top.
        .id(selectedTab)
    }

    private func pageHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 28, weight: .semibold))
                .foregroundColor(TrollCarePage.textPrimary)
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundColor(TrollCarePage.textSecondary)
        }
        .padding(.bottom, 8)
    }

    /// Cards side by side, all as tall as the tallest.
    private func cardRow<RowContent: View>(@ViewBuilder _ rowContent: () -> RowContent) -> some View {
        HStack(alignment: .top, spacing: 16) {
            rowContent()
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func idleText(_ idleSeconds: TimeInterval) -> String {
        idleSeconds < 2 ? "active now" : "\(Int(idleSeconds)) s ago"
    }

    private func minutesText(_ seconds: TimeInterval) -> String {
        seconds < 60 ? "\(Int(seconds)) s" : "\(Int((seconds / 60).rounded())) min"
    }

    // MARK: Home

    @ViewBuilder
    private var homePage: some View {
        pageHeader(title: greetingText, subtitle: homeSubtitle)
        cardRow {
            focusNowCard
            atTheDeskCard
            eyeRestCard
        }
        cardRow {
            noticedCard
            learnedCard
                .frame(width: sideCardWidth)
        }
    }

    private var greetingText: String {
        let hour = Calendar.current.component(.hour, from: Date())
        if hour < 5 || hour >= 22 { return "It's late, sir." }
        if hour < 12 { return "Good morning, sir." }
        if hour < 18 { return "Good afternoon, sir." }
        return "Good evening, sir."
    }

    private var homeSubtitle: String {
        let dateText = Date().formatted(.dateTime.weekday(.wide).day().month(.wide))
        guard let dayRhythmText = dashboardModel.dayRhythmText else { return dateText }
        return "\(dateText) · your usual day \(dayRhythmText)"
    }

    /// The reference's gauge card: the focus number, a half ring, and how it
    /// moved over the last minutes.
    private var focusNowCard: some View {
        let focusScores = dashboardModel.focusScores
        let focusTrendPercent = TrollFocusTrend.percentChange(
            scoresWithDates: dashboardModel.focusTimeline.map { ($0.date, $0.combinedScore) },
            now: Date()
        )
        return TrollPageCard {
            TrollPageBigNumber(
                valueText: "\(focusScores.combinedScore)",
                label: "Focus now",
                helpText: "Eyes (camera), keyboard, mouse and the window you are in, mixed into one number from 0 to 100 and updated every second."
            )
            ZStack(alignment: .bottom) {
                TrollPageHalfGauge(progress: Double(focusScores.combinedScore) / 100)
                    .frame(width: 180, height: 97)
                VStack(spacing: 0) {
                    Text("vs 5 min before")
                        .font(.system(size: 11))
                        .foregroundColor(TrollCarePage.textTertiary)
                    Text(focusTrendPercent.map { "\($0 >= 0 ? "+" : "")\($0)%" } ?? "—")
                        .font(.system(size: 20, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(TrollCarePage.textPrimary)
                }
                .help(focusTrendPercent == nil ? "Needs 10 minutes of data." : "The last 5 minutes compared with the 5 minutes before.")
            }
            .frame(maxWidth: .infinity)
            Text(focusInputsText)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundColor(TrollCarePage.textTertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
        }
    }

    private var focusInputsText: String {
        let focusScores = dashboardModel.focusScores
        let eyesText = focusScores.cameraScore.map { "\($0)" } ?? "—"
        return "Eyes \(eyesText) · Keys \(focusScores.keyboardScore) · Mouse \(focusScores.mouseScore) · Window \(focusScores.windowScore)"
    }

    private var atTheDeskCard: some View {
        let isPaused = dashboardModel.isBreakReminderPaused
        return TrollPageCard {
            TrollPageBigNumber(
                valueText: dashboardModel.areRemindersEnabled ? TrollCareDayHistory.durationText(minutes: dashboardModel.sittingMinutes) : "Off",
                label: "At the desk",
                helpText: "Since your last real break. Leaving the desk, locking the screen or turning away for long enough counts as a break."
            )
            TrollPageDivider()
            TrollPageDetailRow(title: "Next break question", valueText: nextBreakQuestionText)
            TrollPageDetailRow(title: "Break every", valueText: "\(dashboardModel.sittingLimitMinutes) min")
            Spacer(minLength: 0)
            HStack {
                if dashboardModel.areRemindersEnabled {
                    TrollPageButton(
                        title: isPaused ? "Resume reminders" : "Pause reminders",
                        systemIconName: isPaused ? "play.fill" : "pause.fill"
                    ) {
                        actions.setBreakReminderPaused(!isPaused)
                    }
                    .help(isPaused ? "Troll asks about breaks again." : "No break questions until you resume. Tired and sleep checks go on.")
                } else {
                    TrollPageButton(title: "Open Settings", systemIconName: "gearshape") {
                        selectedTab = .settings
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var nextBreakQuestionText: String {
        guard dashboardModel.areRemindersEnabled else { return "reminders are off" }
        // Short: the narrowest card has room for about 15 characters here.
        if dashboardModel.napEndDate != nil { return "after the nap" }
        if dashboardModel.isOnBreak { return "on a break" }
        if let steppedAwaySince = dashboardModel.steppedAwaySince {
            return "away \(clockText(seconds: Date().timeIntervalSince(steppedAwaySince)))"
        }
        if dashboardModel.isBreakReminderPaused { return "paused" }
        guard let nextBreakReminderDate = dashboardModel.nextBreakReminderDate else { return "after a real break" }
        let minutesLeft = Int((nextBreakReminderDate.timeIntervalSinceNow / 60).rounded(.up))
        return minutesLeft > 0 ? "in \(minutesLeft) min" : "now"
    }

    private var eyeRestCard: some View {
        TrollPageCard {
            TrollPageBigNumber(
                valueText: dashboardModel.isCameraRunning ? "\(dashboardModel.screenGazeMinutes) min" : "—",
                label: "Eyes on the screen",
                helpText: "20-20-20: after \(dashboardModel.eyeRestMinutes) minutes on the screen, look at something far away for 20 seconds. Counted while your face is towards the screen."
            )
            TrollPageDivider()
            if dashboardModel.isCameraRunning {
                TrollPageDetailRow(title: "Next eye rest", valueText: eyeRestStatus.text, valueColor: TrollCarePage.valueColor(for: eyeRestStatus.level))
                TrollPageDetailRow(title: "Rule", valueText: "every \(dashboardModel.eyeRestMinutes) min · 20 s far")
            } else if dashboardModel.isCameraEnabled {
                // Switched on but not running yet: starting, or a problem.
                TrollPageNote(text: dashboardModel.cameraStatusText.isEmpty ? "Starting the camera…" : dashboardModel.cameraStatusText)
            } else {
                TrollPageNote(text: "Needs the camera. The picture stays on this Mac — Troll keeps only numbers.")
                Spacer(minLength: 0)
                HStack {
                    TrollPageButton(title: "Turn on camera", systemIconName: "video", isProminent: true, isEnabled: dashboardModel.areRemindersEnabled) {
                        actions.setCameraEnabled(true)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var noticedCard: some View {
        let recentCareLogLines = Array(dashboardModel.careLog.suffix(8).reversed())
        return TrollPageCard(title: "What Troll noticed", caption: "Recent") {
            if recentCareLogLines.isEmpty {
                TrollPageNote(text: "Nothing yet. Troll writes here when it notices something — a long eye closure, a break, an answer.")
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(recentCareLogLines.enumerated()), id: \.element.id) { lineIndex, careLogLine in
                        if lineIndex > 0 {
                            TrollPageDivider()
                        }
                        careLogRow(careLogLine)
                    }
                }
            }
        }
    }

    private func careLogRow(_ careLogLine: TrollCareDashboardModel.CareLogLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(careLogLine.date.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundColor(TrollCarePage.textTertiary)
                .frame(width: 66, alignment: .leading)
            Image(systemName: careLogLine.symbolName)
                .font(.system(size: 12))
                .foregroundColor(TrollCarePage.accent)
                .frame(width: 16)
            Text(careLogLine.text)
                .font(.system(size: 13))
                .foregroundColor(TrollCarePage.textPrimary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 9)
    }

    /// What Troll learned from its daily look at how you reacted — readable,
    /// and forgettable with one button.
    private var learnedCard: some View {
        let hasLessons = !dashboardModel.careLessonTexts.isEmpty || !dashboardModel.careAdjustmentTexts.isEmpty
        return TrollPageCard(title: "What Troll learned") {
            if !hasLessons {
                TrollPageNote(text: dashboardModel.isSelfReviewEnabled
                    ? "Nothing yet. Once a day Troll reads yesterday's care log (numbers only) and keeps here what it learned about caring for you."
                    : "Learning from your reactions is off (Settings).")
            }
            ForEach(dashboardModel.careLessonTexts, id: \.self) { careLessonText in
                TrollPageIconLine(systemIconName: "sparkles", text: careLessonText)
            }
            ForEach(dashboardModel.careAdjustmentTexts, id: \.self) { careAdjustmentText in
                TrollPageIconLine(systemIconName: "slider.horizontal.3", text: careAdjustmentText)
            }
            if let learnedLimitNote = dashboardModel.learnedLimitNote {
                TrollPageIconLine(systemIconName: "sparkles", text: learnedLimitNote)
            }
            TrollPageDivider()
            TrollPageNote(text: dashboardModel.reactionSummary ?? "Troll has not asked you anything yet. Your answers teach it when to ask.")
            TrollPageDetailRow(title: "Dataset", valueText: "\(dashboardModel.datasetRowCount) rows · numbers only")
            if hasLessons {
                HStack {
                    TrollPageButton(title: "Forget what Troll learned", systemIconName: "arrow.uturn.backward") {
                        actions.forgetCareLessons()
                    }
                    .help("Removes every lesson and puts the settings Troll changed back to how it ships.")
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: Analysis

    @ViewBuilder
    private var analysisPage: some View {
        pageHeader(title: "Analysis", subtitle: "Measured on this Mac — numbers only, no pictures and no words.")
        cardRow {
            atTheMacTodayCard
            breaksTodayCard
            tiredSignsTodayCard
        }
        cardRow {
            focusChartCard
            timeSpentCard
        }
        cardRow {
            yourDaysCard
            patternsCard
        }
        cardRow {
            soundsCard
            bodyAndAttentionCard
                .frame(width: sideCardWidth)
        }
    }

    /// Today's body and attention moments (camera body pose and Apple's
    /// built-in image classifier, on this Mac), from today's care log.
    private var bodyAndAttentionCard: some View {
        let todayCareCounts = dashboardModel.todayCareCounts
        return TrollPageCard(title: "Body & attention", caption: "Today") {
            TrollPageDetailRow(title: "Stretches", valueText: "\(todayCareCounts.stretches)")
            TrollPageDetailRow(title: "Stood up", valueText: "\(todayCareCounts.standUps)×")
            TrollPageDetailRow(title: "Phone seen by the camera", valueText: "\(todayCareCounts.phoneSightings)×")
            TrollPageDetailRow(
                title: "Staring (zoned out?)",
                valueText: todayCareCounts.zonedOutEpisodes > 0
                    ? "\(todayCareCounts.zonedOutEpisodes)× · \(max(1, todayCareCounts.zonedOutSeconds / 60)) min"
                    : "0"
            )
            TrollPageNote(
                text: "A phone held below the camera cannot be seen. Staring is only recorded — a webcam reads mind-wandering poorly.",
                color: TrollCarePage.textTertiary
            )
        }
    }

    private var todayHistoryDay: TrollCareDayHistory.Day? {
        dashboardModel.dayHistory.last { Calendar.current.isDateInToday($0.dayStart) }
    }

    private var atTheMacTodayCard: some View {
        TrollPageCard {
            TrollPageBigNumber(
                valueText: todayHistoryDay.map { TrollCareDayHistory.durationText(minutes: $0.deskMinutes) } ?? "—",
                label: "At the Mac today",
                helpText: "Counted in 5-minute steps while you are at the Mac (Troll's dataset — numbers only)."
            )
            TrollPageDivider()
            TrollPageDetailRow(title: "Your usual day", valueText: dashboardModel.dayRhythmText ?? "learning (3 days)")
            TrollPageDetailRow(title: "Late night from", valueText: dashboardModel.lateNightStartText)
        }
    }

    private var breaksTodayCard: some View {
        let todayCareCounts = dashboardModel.todayCareCounts
        return TrollPageCard {
            TrollPageBigNumber(
                valueText: "\(todayCareCounts.breaks)",
                label: "Breaks today",
                helpText: "Breaks that ended today, from today's care log."
            )
            TrollPageDivider()
            TrollPageDetailRow(title: "Time on breaks", valueText: "\(todayCareCounts.breakMinutes) min")
            TrollPageDetailRow(title: "Questions", valueText: "\(todayCareCounts.questions) asked · \(todayCareCounts.yesAnswers) yes")
            TrollPageDetailRow(
                title: "Silent reminders followed",
                valueText: todayCareCounts.silentNotices > 0 ? "\(todayCareCounts.noticesHeeded) of \(todayCareCounts.silentNotices)" : "—"
            )
        }
    }

    private var tiredSignsTodayCard: some View {
        let todayCareCounts = dashboardModel.todayCareCounts
        // One closure is counted once (at 3 s), even if it grew longer.
        let tiredSignCount = todayCareCounts.longEyeClosures + todayCareCounts.yawns + todayCareCounts.typingFatigueSigns
        return TrollPageCard {
            TrollPageBigNumber(
                valueText: "\(tiredSignCount)",
                label: "Tired signs today",
                helpText: "Eye closures over 3 seconds, yawns, and typing that slowed down — from today's care log."
            )
            TrollPageDivider()
            TrollPageDetailRow(title: "Eyes closed over 3 s", valueText: "\(todayCareCounts.longEyeClosures)")
            TrollPageDetailRow(title: "Yawns", valueText: "\(todayCareCounts.yawns)")
            TrollPageDetailRow(title: "Typing slowed down", valueText: "\(todayCareCounts.typingFatigueSigns)")
            TrollPageDetailRow(title: "Head down, no typing", valueText: "\(todayCareCounts.phoneEpisodes)")
        }
    }

    private var focusChartCard: some View {
        TrollPageCard(title: "Focus", caption: "Last 30 min") {
            if dashboardModel.focusTimeline.count < 2 {
                TrollPageNote(text: "Builds up while you work — one point every 5 seconds.")
                    .frame(maxWidth: .infinity, minHeight: 170, alignment: .center)
            } else {
                Chart {
                    ForEach(dashboardModel.focusTimeline.filter { $0.cameraScore != nil }) { focusPoint in
                        LineMark(
                            x: .value("Time", focusPoint.date),
                            y: .value("Score", focusPoint.cameraScore ?? 0),
                            series: .value("Kind", "Eyes")
                        )
                        .foregroundStyle(TrollCarePage.dayLevelColors[1])
                        .lineStyle(StrokeStyle(lineWidth: 1.4))
                        .interpolationMethod(.monotone)
                    }
                    ForEach(dashboardModel.focusTimeline) { focusPoint in
                        LineMark(
                            x: .value("Time", focusPoint.date),
                            y: .value("Score", focusPoint.combinedScore),
                            series: .value("Kind", "Focus")
                        )
                        .foregroundStyle(TrollCarePage.accent)
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                        .interpolationMethod(.monotone)
                    }
                }
                .chartYScale(domain: 0...100)
                .chartYAxis {
                    AxisMarks(position: .leading, values: [0, 50, 100]) { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6)).foregroundStyle(TrollCarePage.hairline)
                        AxisValueLabel().foregroundStyle(TrollCarePage.textTertiary)
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.6, dash: [2, 4])).foregroundStyle(TrollCarePage.hairline)
                        AxisValueLabel(format: .dateTime.hour().minute()).foregroundStyle(TrollCarePage.textTertiary)
                    }
                }
                .frame(height: 170)
                HStack(spacing: 16) {
                    chartLegendItem(color: TrollCarePage.accent, title: "Focus")
                    chartLegendItem(color: TrollCarePage.dayLevelColors[1], title: "Eyes only")
                }
            }
        }
    }

    private func chartLegendItem(color: Color, title: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(color)
                .frame(width: 14, height: 3)
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(TrollCarePage.textTertiary)
        }
    }

    /// The reference's usage bars: which app and window had the time.
    private var timeSpentCard: some View {
        let recentWork = dashboardModel.recentWork
        let totalSeconds = recentWork.reduce(0) { $0 + $1.seconds }
        let shareRows = recentWork.prefix(5).enumerated().map { rowIndex, timeSpent in
            TrollPageShareRows.ShareRow(
                id: rowIndex,
                share: totalSeconds > 0 ? timeSpent.seconds / totalSeconds : 0,
                title: timeSpent.applicationName,
                detail: timeSpentDetailText(timeSpent),
                isDistraction: timeSpent.distractionKeyword != nil
            )
        }
        return TrollPageCard(title: "Where your time went", caption: "Last 45 min") {
            if shareRows.isEmpty {
                TrollPageNote(text: "Nothing yet. Troll notes which app and window are in front every few seconds — the names stay on this Mac.")
            } else {
                TrollPageShareRows(shareRows: shareRows)
            }
            TrollPageDivider()
            TrollPageDetailRow(title: "Now", valueText: dashboardModel.frontmostApplicationName)
            TrollPageDetailRow(title: "Keyboard · mouse", valueText: "\(idleText(dashboardModel.secondsSinceKeyboard)) · \(idleText(dashboardModel.secondsSinceMouse))")
        }
    }

    private func timeSpentDetailText(_ timeSpent: TrollAppTimeTracker.TimeSpent) -> String {
        var detailParts = [minutesText(timeSpent.seconds)]
        if timeSpent.distractionKeyword != nil { detailParts.append("distraction") }
        if !timeSpent.windowTitle.isEmpty { detailParts.append(timeSpent.windowTitle) }
        return detailParts.joined(separator: " · ")
    }

    /// The reference's grid of days: darker = more time at the Mac.
    private var yourDaysCard: some View {
        let longestDay = dashboardModel.dayHistory.max { $0.deskMinutes < $1.deskMinutes }
        let longestDayCaption = longestDay.flatMap { historyDay in
            historyDay.deskMinutes > 0 ? "Longest day | \(TrollCareDayHistory.durationText(minutes: historyDay.deskMinutes))" : nil
        }
        return TrollPageCard(title: "Your days", caption: longestDayCaption) {
            TrollPageDayGrid(historyDays: dashboardModel.dayHistory, today: Date())
            TrollPageNote(
                text: dashboardModel.dayHistory.isEmpty
                    ? "Fills in day by day while Troll runs. Point at a day for its numbers."
                    : "Point at a day for its numbers.",
                color: TrollCarePage.textTertiary
            )
        }
    }

    /// How the user moves between windows (fuzzy, last 10 min) and whether they look stuck.
    private var patternsCard: some View {
        let windowSwitching = dashboardModel.windowSwitching
        let sessionText = windowSwitching.sessionApplicationNames.sorted().joined(separator: " + ")
        return TrollPageCard(title: "Patterns", caption: "Last 10 min") {
            TrollPageDetailRow(title: "Window switches", valueText: "\(windowSwitching.switches) · \(windowSwitching.distinctPlaces) places")
            TrollPageDetailRow(title: "Working session", valueText: sessionText.isEmpty ? "—" : sessionText)
            TrollPageDetailRow(title: "Messaging opened", valueText: "\(windowSwitching.messagingChecks)×")
            TrollPageDetailRow(title: "Help look-ups", valueText: "\(windowSwitching.helpVisits)×")
            TrollPageDivider()
            TrollPageMeterRow(title: "Scattered", percent: Int((windowSwitching.scatteredDegree * 100).rounded()), isHigherBetter: false)
            TrollPageMeterRow(title: "Stuck", percent: Int((dashboardModel.stuckDegree * 100).rounded()), isHigherBetter: false)
            TrollPageNote(
                text: "Two windows back and forth are one session. Scattered = fast switching between many places. Stuck = two of: searching for help, going back and forth, many corrections.",
                color: TrollCarePage.textTertiary
            )
        }
    }

    /// The room over the last 30 minutes, one lane per kind of sound — a
    /// coarse spectrogram of the day's activity (types only, nothing recorded).
    private var soundsCard: some View {
        TrollPageCard(title: "Sounds", caption: "Last 30 min") {
            if !dashboardModel.isSoundListeningEnabled {
                TrollPageNote(text: "Off. Switch on \u{201C}Listen to sounds\u{201D} in Settings: Troll then hears sound types only — talking, singing, laughing, coughing, eating — never words, and records nothing.")
                HStack {
                    TrollPageButton(title: "Open Settings", systemIconName: "gearshape") {
                        selectedTab = .settings
                    }
                    Spacer(minLength: 0)
                }
            } else {
                let shownSoundKinds = TrollSoundKind.allCases.filter { soundKind in
                    soundKind != .quiet && (dashboardModel.soundLanes[soundKind]?.contains { $0 > 0 } ?? false)
                }
                if shownSoundKinds.isEmpty {
                    TrollPageNote(text: "Nothing clear heard yet.")
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(shownSoundKinds, id: \.self) { soundKind in
                            soundLane(soundKind)
                        }
                        HStack {
                            Text("30 min ago")
                            Spacer(minLength: 8)
                            Text("now")
                        }
                        .font(.system(size: 11))
                        .foregroundColor(TrollCarePage.textTertiary)
                        .padding(.leading, soundLaneLabelWidth)
                    }
                }
                if let soundNowTitle = dashboardModel.soundNowTitle {
                    Text("Now: \(soundNowTitle)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(TrollCarePage.accent)
                }
            }
        }
    }

    private func soundLane(_ soundKind: TrollSoundKind) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: soundKind.systemIconName)
                    .font(.system(size: 12))
                    .foregroundColor(TrollCarePage.textSecondary)
                    .frame(width: 18)
                Text(soundKind.title)
                    .font(.system(size: 12))
                    .foregroundColor(TrollCarePage.textSecondary)
                    .lineLimit(1)
            }
            .frame(width: soundLaneLabelWidth, alignment: .leading)
            HStack(spacing: 2) {
                ForEach(Array((dashboardModel.soundLanes[soundKind] ?? []).enumerated()), id: \.offset) { _, laneShare in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(laneShare > 0 ? TrollCarePage.accent.opacity(0.20 + 0.80 * laneShare) : TrollCarePage.track)
                        .frame(height: 14)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: Settings

    @ViewBuilder
    private var settingsPage: some View {
        pageHeader(title: "Settings", subtitle: "What Troll watches for, and how it reaches you.")
        HStack(alignment: .top, spacing: 16) {
            scenariosCard
            switchesCard
                .frame(width: sideCardWidth)
        }
    }

    private var switchesCard: some View {
        TrollPageCard(title: "Switches") {
            settingsSwitchRow(title: "Break reminders", subtitle: "Troll suggests breaks and checks on you", isOn: dashboardModel.areRemindersEnabled, onChange: actions.setRemindersEnabled)
            settingsSwitchRow(title: "Camera", subtitle: "Notices closed eyes, yawns and looking down", isOn: dashboardModel.isCameraEnabled, onChange: actions.setCameraEnabled)
            settingsSwitchRow(title: "Learn from my reactions", subtitle: "Once a day, from the care log — numbers only", isOn: dashboardModel.isSelfReviewEnabled, onChange: actions.setSelfReviewEnabled)
            settingsSwitchRow(title: "Side bar", subtitle: "Focus, break and eye rest at the screen edge", isOn: dashboardModel.isEdgeBarEnabled, onChange: actions.setEdgeBarEnabled)
            settingsSwitchRow(title: "Listen to sounds", subtitle: "Sound types only (talking, singing, coughing…), on this Mac", isOn: dashboardModel.isSoundListeningEnabled, onChange: actions.setSoundListeningEnabled)
            TrollPageDivider()
            minutesStepperRow(title: "Break every", minutes: dashboardModel.sittingLimitMinutes, step: 5, onChange: actions.setSittingLimitMinutes)
            minutesStepperRow(title: "Nap length", minutes: dashboardModel.napMinutes, step: 1, onChange: actions.setNapMinutes)
            TrollPageDivider()
            HStack {
                Text("Voice")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(TrollCarePage.textPrimary)
                Spacer(minLength: 8)
                HStack(spacing: 2) {
                    careVoiceOption(title: "Gemini", careVoice: .gemini)
                    careVoiceOption(title: "Fish Audio", careVoice: .fishAudio)
                }
                .padding(3)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(TrollCarePage.track))
            }
            TrollPageNote(text: "Gemini: one voice for conversations and care checks (Realtime brain). Fish Audio: says the exact sentence.", color: TrollCarePage.textTertiary)
            TrollPageDivider()
            TrollPageNote(text: "The picture stays on this Mac. Nothing is saved or sent — Troll keeps only numbers.")
        }
    }

    private func settingsSwitchRow(title: String, subtitle: String, isOn: Bool, onChange: @escaping (Bool) -> Void) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(TrollCarePage.textPrimary)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(TrollCarePage.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            TrollSwitch(
                isOn: Binding(get: { isOn }, set: onChange),
                accessibilityTitle: title,
                onTrackColor: TrollCarePage.accent,
                offTrackColor: TrollCarePage.switchOffTrack
            )
        }
    }

    private func minutesStepperRow(title: String, minutes: Int, step: Int, onChange: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(TrollCarePage.textPrimary)
            Spacer(minLength: 8)
            stepButton(systemImageName: "minus", accessibilityTitle: "\(title): less") { onChange(minutes - step) }
            Text("\(minutes) min")
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(TrollCarePage.textPrimary)
                .frame(minWidth: 60)
            stepButton(systemImageName: "plus", accessibilityTitle: "\(title): more") { onChange(minutes + step) }
        }
    }

    private func stepButton(systemImageName: String, accessibilityTitle: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImageName)
                .font(.system(size: 10, weight: .bold))
                .foregroundColor(TrollCarePage.textPrimary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.white))
                .overlay(Circle().strokeBorder(TrollCarePage.hairline, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .accessibilityLabel(accessibilityTitle)
    }

    private func careVoiceOption(title: String, careVoice: TrollCareVoice) -> some View {
        let isSelected = dashboardModel.careVoice == careVoice
        let optionShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return Button(action: { actions.setCareVoice(careVoice) }) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(isSelected ? TrollCarePage.textPrimary : TrollCarePage.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(optionShape.fill(isSelected ? Color.white : Color.clear))
                .overlay(optionShape.strokeBorder(isSelected ? TrollCarePage.hairline : Color.clear, lineWidth: 1))
                .contentShape(optionShape)
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// Every situation Troll Care reacts to: its rule, how often it happened
    /// today, a switch, and "Try" to hear it without waiting for the real thing.
    private var scenariosCard: some View {
        TrollPageCard(title: "Scenarios") {
            TrollPageNote(
                text: dashboardModel.scenarioNotice ?? "What Troll watches for. Try plays a scenario with example numbers — nothing is recorded or started.",
                color: dashboardModel.scenarioNotice == nil ? TrollCarePage.textSecondary : TrollCarePage.warning
            )
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(dashboardModel.scenarioRows.enumerated()), id: \.element.id) { rowIndex, scenarioRow in
                    if rowIndex > 0 {
                        TrollPageDivider()
                    }
                    scenarioRowView(scenarioRow)
                        .padding(.vertical, 11)
                }
            }
        }
    }

    private func scenarioRowView(_ scenarioRow: TrollCareDashboardModel.ScenarioRow) -> some View {
        let careScenario = scenarioRow.scenario
        let isWatching = scenarioRow.isEnabled && scenarioRow.isAvailable
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: careScenario.systemIconName)
                .font(.system(size: 14))
                .foregroundColor(isWatching ? TrollCarePage.accent : TrollCarePage.textTertiary)
                .frame(width: 20)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(careScenario.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(scenarioRow.isEnabled ? TrollCarePage.textPrimary : TrollCarePage.textSecondary)
                        .lineLimit(1)
                    Text(scenarioStatusText(scenarioRow))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(scenarioStatusColor(scenarioRow))
                        .lineLimit(1)
                }
                Text(scenarioRow.ruleText)
                    .font(.system(size: 12))
                    .foregroundColor(TrollCarePage.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            TrollPageButton(title: "Try", isEnabled: dashboardModel.areRemindersEnabled) {
                actions.rehearseScenario(careScenario)
            }
            .help("Troll says and asks what it would in this situation — with example numbers. Nothing is recorded or started.")
            .accessibilityLabel("Try scenario \(careScenario.title)")
            TrollSwitch(
                isOn: Binding(get: { scenarioRow.isEnabled }, set: { actions.setScenarioEnabled(careScenario, $0) }),
                accessibilityTitle: "Scenario \(careScenario.title)",
                onTrackColor: TrollCarePage.accent,
                offTrackColor: TrollCarePage.switchOffTrack
            )
            .padding(.top, 5)
        }
    }

    private func scenarioStatusText(_ scenarioRow: TrollCareDashboardModel.ScenarioRow) -> String {
        if !scenarioRow.isEnabled { return "off" }
        if !scenarioRow.isAvailable { return scenarioRow.scenario.needsMicrophone ? "needs sounds" : "needs camera" }
        guard scenarioRow.countToday > 0 else { return "watching" }
        return "\(scenarioRow.countToday)× today" + (scenarioRow.lastTimeText.map { " · \($0)" } ?? "")
    }

    private func scenarioStatusColor(_ scenarioRow: TrollCareDashboardModel.ScenarioRow) -> Color {
        if !scenarioRow.isEnabled { return TrollCarePage.textTertiary }
        if !scenarioRow.isAvailable { return TrollCarePage.warning }
        return scenarioRow.countToday > 0 ? TrollCarePage.accent : TrollCarePage.good
    }
}

// MARK: - Camera page — left: the eye numbers Troll judges by

struct TrollCareEyesPanel: View {
    @ObservedObject var faceTrackingModel: TrollFaceTrackingModel
    @ObservedObject var dashboardModel: TrollCareDashboardModel

    var body: some View {
        TrollHUDPanel(title: "Eyes — what Troll judges by", systemIconName: "eye") {
            if let eyeState = faceTrackingModel.eyeState, dashboardModel.isCameraRunning {
                if eyeState.isFaceVisible {
                    eyeOpennessGauge(eyeState)
                    LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 10) {
                        eyeFact(title: "Closed now", value: eyeState.areEyesOpen ? "—" : String(format: "%.1f s", eyeState.eyesClosedSeconds))
                        eyeFact(title: "Closed (last min)", value: "\(Int(eyeState.eyesClosedShareLastMinute * 100)) %")
                        eyeFact(title: "Blinks", value: "\(Int(eyeState.blinksPerMinute))/min")
                        eyeFact(title: "Gaze", value: eyeState.gazeText)
                        eyeFact(title: "Head", value: eyeState.lookingDownSeconds > 0 ? "down \(Int(eyeState.lookingDownSeconds)) s" : eyeState.headPoseText)
                        eyeFact(title: "Mouth", value: eyeState.mouthOpenness.map { String(format: "%.2f", $0) } ?? "—")
                        eyeFact(title: "Long closures (10 min)", value: "\(dashboardModel.drowsyEpisodesInTenMinutes)")
                        eyeFact(title: "Yawns (10 min)", value: "\(dashboardModel.yawnsInTenMinutes)")
                        eyeFact(title: "Head down, no typing (15 min)", value: "\(dashboardModel.lookingDownEpisodesInFifteenMinutes)")
                        eyeFact(title: "Camera score", value: "\(eyeState.cameraAttentionScore)")
                    }
                } else {
                    Text("No face in view. If you are at the desk, check the light or the camera angle.")
                        .font(.system(size: 12))
                        .foregroundColor(TrollHUD.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The body is seen even when the face is not (standing up, turning away).
                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 10) {
                    eyeFact(title: "Body", value: dashboardModel.bodyStateText)
                    eyeFact(title: "Phone (classifier)", value: dashboardModel.phoneText)
                }
            } else {
                Text("Turn on the camera to see your eye numbers here.")
                    .font(.system(size: 12))
                    .foregroundColor(TrollHUD.textSecondary)
            }
        }
    }

    private func eyeOpennessGauge(_ eyeState: TrollCareDashboardModel.EyeState) -> some View {
        let gaugeMaximum = max(0.05, (eyeState.openEyeLevel ?? eyeState.eyeOpenness ?? 0.3) * 1.6)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Eye openness")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(TrollHUD.textPrimary)
                Spacer()
                Text(eyeState.eyeOpenness.map { String(format: "now %.3f", $0) } ?? "now —")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(TrollHUD.textSecondary)
            }
            GeometryReader { gaugeGeometry in
                let gaugeWidth = gaugeGeometry.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule()
                        .fill(eyeState.areEyesOpen ? TrollHUD.accent : TrollHUD.warning)
                        .frame(width: gaugeWidth * CGFloat(min(1, (eyeState.eyeOpenness ?? 0) / gaugeMaximum)))
                    if let closedBelowOpenness = eyeState.closedBelowOpenness {
                        Rectangle()
                            .fill(TrollHUD.danger)
                            .frame(width: 2, height: 16)
                            .offset(x: gaugeWidth * CGFloat(min(1, closedBelowOpenness / gaugeMaximum)) - 1)
                    }
                    if let openEyeLevel = eyeState.openEyeLevel {
                        Rectangle()
                            .fill(Color.white.opacity(0.85))
                            .frame(width: 2, height: 16)
                            .offset(x: gaugeWidth * CGFloat(min(1, openEyeLevel / gaugeMaximum)) - 1)
                    }
                }
            }
            .frame(height: 10)
            Text(gaugeCaption(eyeState))
                .font(.system(size: 10))
                .foregroundColor(TrollHUD.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func gaugeCaption(_ eyeState: TrollCareDashboardModel.EyeState) -> String {
        guard let openEyeLevel = eyeState.openEyeLevel, let closedBelowOpenness = eyeState.closedBelowOpenness else {
            return "Learning your open-eye level…"
        }
        return "White: your open level \(String(format: "%.3f", openEyeLevel)) · red: closed below \(String(format: "%.3f", closedBelowOpenness))"
    }

    private func eyeFact(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(TrollHUD.textTertiary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .foregroundColor(TrollHUD.textPrimary)
                .lineLimit(1)
        }
    }
}
