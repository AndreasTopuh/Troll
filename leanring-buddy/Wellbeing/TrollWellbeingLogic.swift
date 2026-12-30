//
//  TrollWellbeingLogic.swift
//  leanring-buddy
//
//  Troll caring for the person at the Mac — only the rules here (no camera,
//  no UI, no network), so every rule is unit-tested.
//
//  Ported from TrackerMode v2.6 (Python):
//  - attention score: modules/attention.py `_analyze_mediapipe` (same points)
//  - eye-closure drowsiness: 3 s drowsy / 15 s microsleep / 60 s deep sleep
//  - blink rate and the "3 drowsy episodes" tolerance (static/js/alerts.js)
//  - distraction keywords and the per-app time tracker (modules/input_tracker.py)
//  New for Troll: the sitting/break coach that decides when to suggest a
//  break, and never talks during a meeting or while Troll is busy.
//
//  MediaPipe's 478-point mesh is replaced by Apple Vision's face landmarks
//  (on-device, no Python). Vision's eye outline has a different scale than
//  MediaPipe's EAR, so "eyes closed" is judged against the person's own
//  open-eye level instead of TrackerMode's fixed 0.2.
//

import CoreGraphics
import Foundation

// MARK: - One camera frame

/// What Troll's camera saw in one frame. Pictures never leave the camera
/// code; only these numbers do.
nonisolated struct TrollFaceReading: Equatable, Sendable {
    let date: Date
    let isFaceVisible: Bool
    /// Eye height ÷ eye width, both eyes averaged. nil when no eyes were found.
    let eyeOpenness: Double?
    /// Where the pupils sit between the eye corners: 0.5 = looking straight.
    let gazeRatio: Double?
    /// Head turned left/right, in radians (Vision yaw).
    let headYawInRadians: Double?
    /// Head tilted up/down, in radians (Vision pitch).
    let headPitchInRadians: Double?
    /// Face centre, 0…1 measured from the LEFT and from the TOP of the image.
    let faceCenterFromTopLeft: CGPoint?
    /// Inner-lip height ÷ mouth width: ~0 closed, ~0.15–0.3 smiling or
    /// talking (measured on steve.jpg), a yawn is wider.
    var mouthOpenness: Double? = nil
    /// Head tilted towards a shoulder, in radians (Vision roll).
    var headRollInRadians: Double? = nil
    /// Face box in the image, 0…1 measured from the LEFT and the TOP.
    var faceBoxFromTopLeft: CGRect? = nil
    /// Vision's landmark outlines (jaw, brows, eyes, nose, lips) as points
    /// 0…1 from the left/top of the image — what the HUD draws as the mesh.
    var landmarkOutlines: [TrollFaceOutline] = []
    var pupilPoints: [CGPoint] = []
    /// Image width ÷ height.
    var imageAspectRatio: Double? = nil
    /// Mean brightness of the camera frame, 0 (black) … 1 (white).
    var frameBrightness: Double? = nil

    /// Eyebrow-to-eye distance ÷ eye width (TrollBrowMeasure) — recorded only.
    var browEyeGap: Double? = nil
    /// A key or the mouse was used within the last 2 seconds (set by the
    /// monitor): whoever types is awake, whatever the eyes look like.
    var isInputActive = false
    /// The user spoke within the last seconds (set by the monitor): a mouth
    /// open while talking is not a yawn.
    var isUserSpeaking = false

    static func noFace(at date: Date) -> TrollFaceReading {
        TrollFaceReading(
            date: date,
            isFaceVisible: false,
            eyeOpenness: nil,
            gazeRatio: nil,
            headYawInRadians: nil,
            headPitchInRadians: nil,
            faceCenterFromTopLeft: nil
        )
    }
}

nonisolated struct TrollFaceOutline: Equatable, Sendable {
    let kind: String
    let points: [CGPoint]
    let isClosed: Bool
}

/// Measurements on Vision's eye landmarks (points in image coordinates).
nonisolated enum TrollFaceGeometry {
    /// Eye height ÷ eye width — TrackerMode's Eye Aspect Ratio idea applied
    /// to Vision's eye outline. Larger = more open.
    static func eyeOpenness(eyeOutlinePoints: [CGPoint]) -> Double? {
        guard eyeOutlinePoints.count >= 4 else { return nil }
        let horizontalPositions = eyeOutlinePoints.map(\.x)
        let verticalPositions = eyeOutlinePoints.map(\.y)
        guard let leftmostX = horizontalPositions.min(), let rightmostX = horizontalPositions.max(),
              let lowestY = verticalPositions.min(), let highestY = verticalPositions.max() else { return nil }
        let eyeWidth = rightmostX - leftmostX
        guard eyeWidth > 0 else { return nil }
        return Double((highestY - lowestY) / eyeWidth)
    }

    /// Pupil position between the two eye corners: 0 at one corner, 1 at the
    /// other (TrackerMode `_calculate_gaze_ratio`).
    static func gazeRatio(eyeOutlinePoints: [CGPoint], pupil: CGPoint) -> Double? {
        guard let leftmostX = eyeOutlinePoints.map(\.x).min(),
              let rightmostX = eyeOutlinePoints.map(\.x).max(),
              rightmostX > leftmostX else { return nil }
        return Double((pupil.x - leftmostX) / (rightmostX - leftmostX))
    }
}

// MARK: - Attention (TrackerMode attention.py)

nonisolated enum TrollGazeDirection: String, Sendable {
    case center, left, right, unknown
}

nonisolated enum TrollHeadPose: String, Sendable {
    case forward, lookingDown, lookingUp, turnedAside, unknown
}

nonisolated enum TrollDrowsinessLevel: Int, Comparable, Sendable {
    case none = 0
    case drowsy
    case microsleep
    case deepSleep

    static func < (lhs: TrollDrowsinessLevel, rhs: TrollDrowsinessLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var logName: String {
        switch self {
        case .none: return "awake"
        case .drowsy: return "drowsy"
        case .microsleep: return "microsleep"
        case .deepSleep: return "deep sleep"
        }
    }
}

nonisolated struct TrollAttentionResult: Equatable, Sendable {
    let date: Date
    let isFaceVisible: Bool
    let areEyesOpen: Bool
    let gazeDirection: TrollGazeDirection
    let headPose: TrollHeadPose
    let isFaceCentered: Bool
    let blinksPerMinute: Double
    let eyesClosedSeconds: TimeInterval
    let drowsiness: TrollDrowsinessLevel
    /// Set only on the reading where one eye closure first reaches a level,
    /// so a 20-second closure counts one drowsy and one microsleep episode.
    let newlyReachedDrowsiness: TrollDrowsinessLevel?
    let attentionScore: Int
    /// True on the one reading where a yawn (mouth wide open ≥ 2 s) is recognised.
    var newlyDetectedYawn = false
    var mouthOpenness: Double? = nil
    /// How long the head has been bowed (e.g. over a phone), 0 when not.
    var lookingDownSeconds: TimeInterval = 0
    /// Share of the last minute the eyes were closed (PERCLOS-style).
    var eyesClosedShareLastMinute: Double = 0
    /// Set on the reading where an eye closure of at least 1 s ends (eyes
    /// open again, head turned, or face gone): how long it lasted in total.
    var endedEyeClosureSeconds: TimeInterval? = nil
    /// True on the reading where the eye levels were thrown away and are
    /// learned again, because "closed" could not be true (see the analyzer).
    var didRelearnEyeLevels = false
}

nonisolated struct TrollAttentionAnalyzer {
    // TrackerMode's eye-closure levels.
    static let drowsyAfterEyesClosedSeconds: TimeInterval = 3
    static let microsleepAfterEyesClosedSeconds: TimeInterval = 15
    static let deepSleepAfterEyesClosedSeconds: TimeInterval = 60

    /// Eyes count as closed below this share of the person's open-eye level.
    static let closedShareOfOpenEyeLevel = 0.6
    /// Until this many readings exist (~5 s), eyes are not judged at all —
    /// a fixed threshold would be wrong for some faces and cameras.
    static let readingsNeededForOpenEyeLevel = 40
    /// ~5 minutes of open-eye readings at 8 frames per second; the open-eye
    /// level is their 80th percentile.
    static let maximumEyeOpennessReadingsKept = 2_400
    static let readingsBetweenOpenEyeLevelUpdates = 16
    static let eyesClosedSecondsBeforeRelearning: TimeInterval = 300
    /// Yawn = mouth openness at least this for at least `yawnSeconds`. Research
    /// uses MAR ≈ 0.3–0.5 held ≥ 1.5–2 s; a broad smile measured 0.31 here.
    static let yawnMouthOpenness = 0.45
    static let yawnSeconds: TimeInterval = 2
    static let readingsNeededForEyesClosedShare = 40
    /// Lowered eyes (looking at the keyboard or the bottom of the screen) are
    /// much narrower than wide-open ones, yet open. On 2026-11-16 the open
    /// level was 0.42–0.49 and lowered eyes at 0.18–0.26 counted as "closed"
    /// (threshold 0.25–0.29): nine "3-second closures" in four minutes and
    /// "eyes closed 74 % of the last minute" while the user was answering
    /// questions. So the analyzer also learns what the eyes look like while
    /// the hands are busy — awake for sure — and "closed" must be below that.
    static let activeReadingsNeededForAwakeLevel = 80
    static let maximumActiveReadingsKept = 1_200
    static let closedShareOfAwakeLowLevel = 0.85
    /// …but never so low that really closed eyes pass as open: measured on
    /// this user, closed eyes read 0.41 of the open level (0.125 of 0.308).
    static let lowestClosedShareOfOpenEyeLevel = 0.45
    /// Eyes "closed" for half of the last minute while a key or the mouse was
    /// used in the last seconds cannot be true: the levels are learned again.
    static let implausibleClosedShareWhileActive = 0.5
    static let inputWithinSecondsMeansAwake: TimeInterval = 15
    /// Eye height ÷ width outside this range is a landmark error (part of the
    /// face out of the picture, a steep angle), not an eye. On 2026-11-16 the
    /// open level was learned as 1.179 — an eye taller than wide — and normal
    /// eyes at 0.29 then read as closed. Such readings are not judged or learned.
    static let plausibleEyeOpenness: ClosedRange<Double> = 0.02...0.85
    /// When the user says "I wasn't asleep / I was on my phone", the eye
    /// readings of this many seconds before are taken as awake eyes.
    static let secondsOfReadingsACorrectionCovers: TimeInterval = 120
    /// Closures shorter than this are blinks and are not reported as "ended".
    static let minimumReportedClosureSeconds: TimeInterval = 1

    static let scoreHistoryLength = 60
    static let turnedAsideYawInRadians = 0.45
    /// Head tilt away from the person's usual position that counts as looking
    /// down/up. Positive Vision pitch = chin down: both people looking down at
    /// a desk in steve.jpg measured +0.41 and +0.44. The 😴 log line prints
    /// the raw pitch so the 0.3 limit can be checked on a real session.
    static let tiltedPitchInRadians = 0.3

    private var eyeOpennessReadings: [Double] = []
    private var readingsSinceOpenEyeLevelUpdate = 0
    private(set) var openEyeLevel: Double?
    private var eyesClosedSince: Date?
    private var highestDrowsinessInCurrentClosure: TrollDrowsinessLevel = .none
    private var wereEyesClosedOnPreviousReading = false
    private var blinkDates: [Date] = []
    private var firstReadingDate: Date?
    private var consecutiveReadingsWithoutFace = 0
    private var usualHeadPitchInRadians: Double?
    private(set) var recentAttentionScores: [Int] = []
    private var mouthWideOpenSince: Date?
    private var hasCountedCurrentYawn = false
    private var lookingDownSince: Date?
    private var judgedEyeStates: [(date: Date, wereClosed: Bool)] = []
    private var currentClosureSeconds: TimeInterval = 0
    private var opennessWhileActiveReadings: [Double] = []
    /// Judgeable eye readings of the last two minutes, for corrections.
    private var recentOpennessReadings: [(date: Date, openness: Double)] = []
    /// What the user's own correction showed awake eyes to look like.
    private(set) var correctedAwakeOpenness: Double?
    private var activeReadingsSinceAwakeLevelUpdate = 0
    /// The low end (10th percentile) of the eye openness seen while the user typed or moved the mouse.
    private(set) var awakeLowOpenness: Double?
    private var lastInputActiveDate: Date?

    /// Below this the eyes count as closed; nil until the open level is known.
    var closedBelowOpenness: Double? {
        guard let openEyeLevel else { return nil }
        let belowTheOpenLevel = openEyeLevel * Self.closedShareOfOpenEyeLevel
        let knownAwakeLows = [awakeLowOpenness, correctedAwakeOpenness].compactMap { $0 }
        guard let lowestKnownAwake = knownAwakeLows.min() else { return belowTheOpenLevel }
        let belowAwakeEyes = lowestKnownAwake * Self.closedShareOfAwakeLowLevel
        return min(belowTheOpenLevel, max(belowAwakeEyes, openEyeLevel * Self.lowestClosedShareOfOpenEyeLevel))
    }

    /// Mean of the last 60 scores (TrackerMode `get_smoothed_score`).
    var smoothedAttentionScore: Int? {
        guard !recentAttentionScores.isEmpty else { return nil }
        return recentAttentionScores.reduce(0, +) / recentAttentionScores.count
    }

    static func drowsinessLevel(forEyesClosedSeconds eyesClosedSeconds: TimeInterval) -> TrollDrowsinessLevel {
        if eyesClosedSeconds > deepSleepAfterEyesClosedSeconds { return .deepSleep }
        if eyesClosedSeconds > microsleepAfterEyesClosedSeconds { return .microsleep }
        if eyesClosedSeconds > drowsyAfterEyesClosedSeconds { return .drowsy }
        return .none
    }

    /// TrackerMode's score, point for point.
    static func attentionScore(
        areEyesOpen: Bool,
        gazeDirection: TrollGazeDirection,
        headPose: TrollHeadPose,
        isFaceCentered: Bool,
        blinksPerMinute: Double
    ) -> Int {
        var attentionScore = 40
        attentionScore += areEyesOpen ? 15 : -15
        switch gazeDirection {
        case .center: attentionScore += 20
        case .left, .right: attentionScore += 5
        case .unknown: break
        }
        switch headPose {
        case .forward: attentionScore += 20
        case .lookingDown: attentionScore -= 10
        case .turnedAside: attentionScore += 5
        case .lookingUp, .unknown: break
        }
        if isFaceCentered { attentionScore += 10 }
        if (10...25).contains(blinksPerMinute) {
            attentionScore += 5
        } else if blinksPerMinute > 35 {
            attentionScore -= 5
        }
        return max(0, min(100, attentionScore))
    }

    mutating func analyze(_ faceReading: TrollFaceReading) -> TrollAttentionResult {
        let readingDate = faceReading.date
        if firstReadingDate == nil { firstReadingDate = readingDate }
        blinkDates.removeAll { readingDate.timeIntervalSince($0) > 60 }
        judgedEyeStates.removeAll { readingDate.timeIntervalSince($0.date) > 60 }

        guard faceReading.isFaceVisible else {
            consecutiveReadingsWithoutFace += 1
            mouthWideOpenSince = nil
            hasCountedCurrentYawn = false
            lookingDownSince = nil
            let closureEndedByLosingTheFace = finishCurrentEyeClosure()
            highestDrowsinessInCurrentClosure = .none
            wereEyesClosedOnPreviousReading = false
            let noFaceScore = max(0, 20 - consecutiveReadingsWithoutFace * 2)
            rememberScore(noFaceScore)
            var noFaceResult = TrollAttentionResult(
                date: readingDate,
                isFaceVisible: false,
                areEyesOpen: false,
                gazeDirection: .unknown,
                headPose: .unknown,
                isFaceCentered: false,
                blinksPerMinute: blinksPerMinute(at: readingDate),
                eyesClosedSeconds: 0,
                drowsiness: .none,
                newlyReachedDrowsiness: nil,
                attentionScore: noFaceScore
            )
            noFaceResult.endedEyeClosureSeconds = closureEndedByLosingTheFace
            return noFaceResult
        }
        consecutiveReadingsWithoutFace = 0

        // 1. Head pose from Vision's yaw/pitch; pitch is compared with the
        //    person's usual pitch because cameras sit at different heights.
        let headPose: TrollHeadPose
        if let headYaw = faceReading.headYawInRadians, abs(headYaw) > Self.turnedAsideYawInRadians {
            headPose = .turnedAside
        } else if let headPitch = faceReading.headPitchInRadians {
            let usualPitch = usualHeadPitchInRadians ?? headPitch
            let pitchDifference = headPitch - usualPitch
            if pitchDifference > Self.tiltedPitchInRadians {
                headPose = .lookingDown
            } else if pitchDifference < -Self.tiltedPitchInRadians {
                headPose = .lookingUp
            } else {
                headPose = .forward
            }
            // Follow the usual angle quickly while forward, very slowly otherwise:
            // a first frame taken while looking down cannot lock it wrong (fixed
            // within ~3 min), yet ~2 min of reading a phone stays "looking down".
            let followShare = headPose == .forward ? 0.02 : 0.0005
            usualHeadPitchInRadians = usualPitch * (1 - followShare) + headPitch * followShare
        } else {
            headPose = faceReading.headYawInRadians == nil ? .unknown : .forward
        }

        // 2. Eyes: open/closed against the person's own open-eye level. Not
        //    judged while the head is tilted or turned — seen from an angle,
        //    open eyes look narrow (looking down at a phone is not sleeping).
        var areEyesOpen = true
        var eyesClosedSeconds: TimeInterval = 0
        var drowsiness = TrollDrowsinessLevel.none
        var newlyReachedDrowsiness: TrollDrowsinessLevel?
        var endedEyeClosureSeconds: TimeInterval?
        let canJudgeEyes = headPose == .forward || headPose == .unknown
        if faceReading.isInputActive { lastInputActiveDate = readingDate }
        let plausibleEyeOpenness = faceReading.eyeOpenness.flatMap { Self.plausibleEyeOpenness.contains($0) ? $0 : nil }
        if let eyeOpenness = plausibleEyeOpenness, canJudgeEyes {
            recentOpennessReadings.append((readingDate, eyeOpenness))
            recentOpennessReadings.removeAll { readingDate.timeIntervalSince($0.date) > Self.secondsOfReadingsACorrectionCovers }
            if let closedBelowOpenness {
                areEyesOpen = eyeOpenness >= closedBelowOpenness
            }
            // Busy hands: these are awake eyes, however narrow.
            if faceReading.isInputActive { rememberOpennessWhileActive(eyeOpenness) }
            // Learn the open-eye level only from open eyes, so a long closure
            // cannot drag it down and make closed eyes look "open".
            if areEyesOpen { rememberEyeOpenness(eyeOpenness) }
            if areEyesOpen {
                endedEyeClosureSeconds = finishCurrentEyeClosure()
                highestDrowsinessInCurrentClosure = .none
            } else {
                if !wereEyesClosedOnPreviousReading {
                    blinkDates.append(readingDate)
                    eyesClosedSince = readingDate
                }
                // Nobody types or moves the mouse asleep: with busy hands this
                // is looking down, and the closure does not grow.
                if faceReading.isInputActive { eyesClosedSince = readingDate }
                eyesClosedSeconds = readingDate.timeIntervalSince(eyesClosedSince ?? readingDate)
                currentClosureSeconds = eyesClosedSeconds
                drowsiness = Self.drowsinessLevel(forEyesClosedSeconds: eyesClosedSeconds)
                if drowsiness > highestDrowsinessInCurrentClosure {
                    highestDrowsinessInCurrentClosure = drowsiness
                    newlyReachedDrowsiness = drowsiness
                }
                // "Closed" for 5 minutes is more likely a changed camera angle
                // or light than sleep at the desk: learn the level again.
                if eyesClosedSeconds > Self.eyesClosedSecondsBeforeRelearning {
                    openEyeLevel = nil
                    eyeOpennessReadings = []
                    endedEyeClosureSeconds = finishCurrentEyeClosure()
                }
            }
            wereEyesClosedOnPreviousReading = !areEyesOpen
        } else {
            endedEyeClosureSeconds = finishCurrentEyeClosure()
            highestDrowsinessInCurrentClosure = .none
            wereEyesClosedOnPreviousReading = false
        }

        // 3. Gaze (TrackerMode: 0.35–0.65 is the centre).
        let gazeDirection: TrollGazeDirection
        if let gazeRatio = faceReading.gazeRatio {
            if gazeRatio < 0.35 {
                gazeDirection = .left
            } else if gazeRatio > 0.65 {
                gazeDirection = .right
            } else {
                gazeDirection = .center
            }
        } else {
            gazeDirection = .unknown
        }

        // 4. Face position (TrackerMode: x 0.25–0.75, y 0.2–0.65 from the top).
        var isFaceCentered = false
        if let faceCenter = faceReading.faceCenterFromTopLeft {
            isFaceCentered = faceCenter.x > 0.25 && faceCenter.x < 0.75 && faceCenter.y > 0.2 && faceCenter.y < 0.65
        }

        // 5. Yawn: mouth wide open for at least 2 s, counted once per yawn.
        var newlyDetectedYawn = false
        if let mouthOpenness = faceReading.mouthOpenness, mouthOpenness >= Self.yawnMouthOpenness, !faceReading.isUserSpeaking {
            let wideOpenSince = mouthWideOpenSince ?? readingDate
            if mouthWideOpenSince == nil {
                mouthWideOpenSince = readingDate
                hasCountedCurrentYawn = false
            }
            if !hasCountedCurrentYawn, readingDate.timeIntervalSince(wideOpenSince) >= Self.yawnSeconds {
                hasCountedCurrentYawn = true
                newlyDetectedYawn = true
            }
        } else {
            mouthWideOpenSince = nil
            hasCountedCurrentYawn = false
        }

        // 6. Head bowed (phone, notes): how long without a break.
        if headPose == .lookingDown {
            if lookingDownSince == nil { lookingDownSince = readingDate }
        } else {
            lookingDownSince = nil
        }

        // 7. PERCLOS-style share of the last minute with closed eyes.
        //    (A frame with busy hands is an awake frame, whatever the eyes read.)
        if canJudgeEyes, plausibleEyeOpenness != nil, openEyeLevel != nil {
            judgedEyeStates.append((readingDate, !areEyesOpen && !faceReading.isInputActive))
        }

        let currentBlinksPerMinute = blinksPerMinute(at: readingDate)
        let attentionScore = Self.attentionScore(
            areEyesOpen: areEyesOpen,
            gazeDirection: gazeDirection,
            headPose: headPose,
            isFaceCentered: isFaceCentered,
            blinksPerMinute: currentBlinksPerMinute
        )
        rememberScore(attentionScore)
        var attentionResult = TrollAttentionResult(
            date: readingDate,
            isFaceVisible: true,
            areEyesOpen: areEyesOpen,
            gazeDirection: gazeDirection,
            headPose: headPose,
            isFaceCentered: isFaceCentered,
            blinksPerMinute: currentBlinksPerMinute,
            eyesClosedSeconds: eyesClosedSeconds,
            drowsiness: drowsiness,
            newlyReachedDrowsiness: newlyReachedDrowsiness,
            attentionScore: attentionScore
        )
        attentionResult.endedEyeClosureSeconds = endedEyeClosureSeconds
        attentionResult.newlyDetectedYawn = newlyDetectedYawn
        attentionResult.mouthOpenness = faceReading.mouthOpenness
        attentionResult.lookingDownSeconds = lookingDownSince.map { readingDate.timeIntervalSince($0) } ?? 0
        if judgedEyeStates.count >= Self.readingsNeededForEyesClosedShare {
            attentionResult.eyesClosedShareLastMinute = Double(judgedEyeStates.filter(\.wereClosed).count) / Double(judgedEyeStates.count)
        }
        // "Closed half of the last minute" with busy hands is impossible:
        // the levels are wrong (new light, new angle, glasses) → learn again.
        if attentionResult.eyesClosedShareLastMinute >= Self.implausibleClosedShareWhileActive,
           let lastInputActiveDate, readingDate.timeIntervalSince(lastInputActiveDate) <= Self.inputWithinSecondsMeansAwake {
            relearnEyeLevels()
            attentionResult.didRelearnEyeLevels = true
        }
        return attentionResult
    }

    private mutating func relearnEyeLevels() {
        openEyeLevel = nil
        eyeOpennessReadings = []
        readingsSinceOpenEyeLevelUpdate = 0
        awakeLowOpenness = nil
        opennessWhileActiveReadings = []
        correctedAwakeOpenness = nil
        recentOpennessReadings = []
        judgedEyeStates = []
        eyesClosedSince = nil
        currentClosureSeconds = 0
        highestDrowsinessInCurrentClosure = .none
        wereEyesClosedOnPreviousReading = false
    }

    /// The user said the eyes were open ("I was on my phone, not asleep"):
    /// the readings of the last two minutes are awake eyes from now on, the
    /// running closure ends and the last minute no longer counts as closed.
    /// Returns the openness taken as awake (nil = nothing to learn from).
    @discardableResult
    mutating func learnFromAwakeCorrection(at date: Date) -> Double? {
        let coveredReadings = recentOpennessReadings
            .filter { date.timeIntervalSince($0.date) <= Self.secondsOfReadingsACorrectionCovers }
            .map(\.openness)
            .sorted()
        eyesClosedSince = nil
        currentClosureSeconds = 0
        highestDrowsinessInCurrentClosure = .none
        wereEyesClosedOnPreviousReading = false
        judgedEyeStates = judgedEyeStates.map { ($0.date, false) }
        guard !coveredReadings.isEmpty else { return nil }
        let lowestAwakeOpenness = coveredReadings[Int(Double(coveredReadings.count - 1) * 0.1)]
        correctedAwakeOpenness = min(correctedAwakeOpenness ?? lowestAwakeOpenness, lowestAwakeOpenness)
        return lowestAwakeOpenness
    }

    private mutating func rememberOpennessWhileActive(_ eyeOpenness: Double) {
        opennessWhileActiveReadings.append(eyeOpenness)
        if opennessWhileActiveReadings.count > Self.maximumActiveReadingsKept {
            opennessWhileActiveReadings.removeFirst(opennessWhileActiveReadings.count - Self.maximumActiveReadingsKept)
        }
        activeReadingsSinceAwakeLevelUpdate += 1
        guard opennessWhileActiveReadings.count >= Self.activeReadingsNeededForAwakeLevel,
              awakeLowOpenness == nil || activeReadingsSinceAwakeLevelUpdate >= Self.readingsBetweenOpenEyeLevelUpdates else { return }
        activeReadingsSinceAwakeLevelUpdate = 0
        let sortedActiveReadings = opennessWhileActiveReadings.sorted()
        awakeLowOpenness = sortedActiveReadings[Int(Double(sortedActiveReadings.count - 1) * 0.1)]
    }

    /// Ends the running eye closure (if any) and returns how long it lasted —
    /// nil for none or for a blink shorter than 1 s.
    private mutating func finishCurrentEyeClosure() -> TimeInterval? {
        defer {
            eyesClosedSince = nil
            currentClosureSeconds = 0
        }
        guard eyesClosedSince != nil, currentClosureSeconds >= Self.minimumReportedClosureSeconds else { return nil }
        return currentClosureSeconds
    }

    /// Blinks in the last minute (TrackerMode counted the whole session,
    /// which hides changes late in a long day).
    private func blinksPerMinute(at date: Date) -> Double {
        let observedSeconds = min(60, max(1, date.timeIntervalSince(firstReadingDate ?? date)))
        return Double(blinkDates.count) * 60 / observedSeconds
    }

    private mutating func rememberEyeOpenness(_ eyeOpenness: Double) {
        eyeOpennessReadings.append(eyeOpenness)
        if eyeOpennessReadings.count > Self.maximumEyeOpennessReadingsKept {
            eyeOpennessReadings.removeFirst(eyeOpennessReadings.count - Self.maximumEyeOpennessReadingsKept)
        }
        readingsSinceOpenEyeLevelUpdate += 1
        guard eyeOpennessReadings.count >= Self.readingsNeededForOpenEyeLevel,
              openEyeLevel == nil || readingsSinceOpenEyeLevelUpdate >= Self.readingsBetweenOpenEyeLevelUpdates else { return }
        readingsSinceOpenEyeLevelUpdate = 0
        let sortedReadings = eyeOpennessReadings.sorted()
        openEyeLevel = sortedReadings[Int(Double(sortedReadings.count - 1) * 0.8)]
    }

    private mutating func rememberScore(_ attentionScore: Int) {
        recentAttentionScores.append(attentionScore)
        if recentAttentionScores.count > Self.scoreHistoryLength {
            recentAttentionScores.removeFirst()
        }
    }
}

// MARK: - Where the time went (TrackerMode WindowTimeTracker)

nonisolated enum TrollDistractionClassifier {
    /// TrackerMode's DEFAULT_DISTRACTIONS, matched against app name + window title.
    static let defaultDistractionKeywords = [
        "youtube", "netflix", "tiktok", "instagram", "facebook",
        "twitter", "reddit", "twitch", "discord", "whatsapp",
        "telegram", "spotify", "steam", "epic games"
    ]

    static func matchedDistractionKeyword(applicationName: String, windowTitle: String) -> String? {
        let searchedText = (applicationName + " " + windowTitle).lowercased()
        return defaultDistractionKeywords.first { searchedText.contains($0) }
    }
}

nonisolated struct TrollAppTimeTracker {
    struct Visit: Equatable {
        let applicationName: String
        let windowTitle: String
        let startDate: Date
        var lastSeenDate: Date
    }

    struct TimeSpent: Equatable {
        let applicationName: String
        let windowTitle: String
        let seconds: TimeInterval
        let distractionKeyword: String?
    }

    /// Samples further apart than this (idle, locked, away) end a visit.
    static let maximumGapInsideOneVisit: TimeInterval = 30
    static let keptHistory: TimeInterval = 3 * 60 * 60

    private(set) var visits: [Visit] = []

    mutating func record(applicationName: String, windowTitle: String, at date: Date) {
        if let lastVisit = visits.last,
           lastVisit.applicationName == applicationName,
           lastVisit.windowTitle == windowTitle,
           date.timeIntervalSince(lastVisit.lastSeenDate) <= Self.maximumGapInsideOneVisit {
            visits[visits.count - 1].lastSeenDate = date
        } else {
            visits.append(Visit(applicationName: applicationName, windowTitle: windowTitle, startDate: date, lastSeenDate: date))
        }
        visits.removeAll { date.timeIntervalSince($0.lastSeenDate) > Self.keptHistory }
    }

    /// Time per app + window between two dates, longest first.
    func timeSpent(since startDate: Date, until endDate: Date) -> [TimeSpent] {
        var secondsByVisitKey: [String: (applicationName: String, windowTitle: String, seconds: TimeInterval)] = [:]
        for visit in visits {
            let clippedStart = max(visit.startDate, startDate)
            let clippedEnd = min(visit.lastSeenDate, endDate)
            guard clippedEnd > clippedStart else { continue }
            let visitKey = visit.applicationName + "\u{1F}" + visit.windowTitle
            let previousSeconds = secondsByVisitKey[visitKey]?.seconds ?? 0
            secondsByVisitKey[visitKey] = (visit.applicationName, visit.windowTitle, previousSeconds + clippedEnd.timeIntervalSince(clippedStart))
        }
        return secondsByVisitKey.values
            .sorted { $0.seconds > $1.seconds }
            .map {
                TimeSpent(
                    applicationName: $0.applicationName,
                    windowTitle: $0.windowTitle,
                    seconds: $0.seconds,
                    distractionKeyword: TrollDistractionClassifier.matchedDistractionKeyword(applicationName: $0.applicationName, windowTitle: $0.windowTitle)
                )
            }
    }
}

// MARK: - Meetings

nonisolated enum TrollMeetingDetector {
    static let meetingApplicationBundleIdentifiers: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams", "com.microsoft.teams2", "com.apple.FaceTime",
        "com.cisco.webexmeetingsapp", "com.webex.meetingmanager", "Cisco-Systems.Spark"
    ]
    static let meetingWindowTitleFragments = ["meet.google.com", "google meet", "meet - ", "zoom meeting", "microsoft teams"]

    /// True when the frontmost window is a call — Troll never speaks then.
    static func looksLikeMeeting(bundleIdentifier: String?, windowTitle: String) -> Bool {
        if let bundleIdentifier, meetingApplicationBundleIdentifiers.contains(bundleIdentifier) { return true }
        let lowercasedWindowTitle = windowTitle.lowercased()
        return meetingWindowTitleFragments.contains { lowercasedWindowTitle.contains($0) }
    }
}

// MARK: - Care scenarios

/// Every situation Troll Care reacts to — one list for the rules, the
/// switches in the Troll Care window and today's counts.
nonisolated enum TrollCareScenario: String, CaseIterable, Codable, Sendable {
    case sittingBreak
    case tired
    case dozing
    case phone
    case distracted
    case stuck
    case meal
    case lateNight
    case eyeRest
    case tooClose
    case dimLight
    case coughing
    case welcomeBack

    enum Kind: String, Sendable {
        /// Troll asks a yes/no question.
        case question
        /// One spoken sentence, no answer needed.
        case nudge
        case greeting
    }

    var kind: Kind {
        switch self {
        case .sittingBreak, .tired, .dozing, .phone, .distracted, .stuck, .meal, .lateNight: return .question
        case .eyeRest, .tooClose, .dimLight, .coughing: return .nudge
        case .welcomeBack: return .greeting
        }
    }

    /// True when only the camera can notice it.
    var needsCamera: Bool {
        switch self {
        case .tired, .dozing, .phone, .eyeRest, .tooClose, .dimLight: return true
        case .sittingBreak, .distracted, .stuck, .meal, .lateNight, .coughing, .welcomeBack: return false
        }
    }

    /// True when only the microphone (sound types, on this Mac) can notice it.
    var needsMicrophone: Bool { self == .coughing }

    var title: String {
        switch self {
        case .sittingBreak: return "Break"
        case .tired: return "Tired"
        case .dozing: return "Fell asleep"
        case .phone: return "Phone"
        case .distracted: return "Distracted"
        case .stuck: return "Stuck"
        case .meal: return "Meal"
        case .lateNight: return "Late night"
        case .eyeRest: return "Eye rest"
        case .tooClose: return "Too close"
        case .dimLight: return "Dim light"
        case .coughing: return "Coughing"
        case .welcomeBack: return "Welcome back"
        }
    }

    var systemIconName: String {
        switch self {
        case .sittingBreak: return "cup.and.saucer"
        case .tired: return "eye.slash"
        case .dozing: return "bed.double"
        case .phone: return "iphone"
        case .distracted: return "play.rectangle"
        case .stuck: return "lifepreserver"
        case .meal: return "fork.knife"
        case .lateNight: return "moon.stars"
        case .eyeRest: return "eyes"
        case .tooClose: return "viewfinder"
        case .dimLight: return "lightbulb"
        case .coughing: return "allergens"
        case .welcomeBack: return "figure.walk"
        }
    }

    /// "When → what Troll does", written from the settings so the text can
    /// never disagree with the rule.
    func ruleText(settings: TrollWellbeingSettings, napMinutes: Int) -> String {
        switch self {
        case .sittingBreak:
            return "At the desk \(settings.sittingLimitMinutes) min → asks if you want a 5-minute break."
        case .tired:
            return "Eyes closed over 3 s or a yawn, \(settings.drowsyEpisodesBeforeTiredReminder)× in \(settings.tiredEpisodeWindowMinutes) min → \"are you tired?\" and a \(napMinutes)-min nap offer."
        case .dozing:
            return "Eyes closed 15 s → alarm and asked at once. Say yes and Troll wakes you after \(napMinutes) min."
        case .phone:
            return "Head down \(Int(settings.lookingDownSecondsForEpisode)) s without typing, \(settings.lookingDownEpisodesBeforeFocusCheck)× in \(settings.lookingDownEpisodeWindowMinutes) min → \"still focused?\"; or \(settings.awayFromScreenMinutesBeforeCheck) min looking away from the screen with your hands still → \"on your phone?\""
        case .distracted:
            return "\(settings.distractionMinutesBeforeCheck) of the last \(settings.distractionWindowMinutes) min on YouTube, Netflix, social media…, or \(settings.scatteredMinutesBeforeCheck) min jumping between many windows → \"back to work?\""
        case .stuck:
            return "\(settings.stuckMinutesBeforeOffer) min searching for help and going back and forth (or correcting much more than usual) → \"want me to help find a way through?\" — yes and Troll looks at the screen with you."
        case .meal:
            return "Still at the desk \(TrollMealTracker.minutesAfterUsualTimeBeforeAsking) min past your usual lunch or dinner time, no long break → \"have you eaten?\" (once per meal; the time is learned from your own meal breaks)."
        case .lateNight:
            return "After \(TrollDayRhythm.clockText(minute: settings.lateNightStartMinute)) (from your usual stopping time, never later than 23:00) with nothing planned, a tired or drifting moment → \"let's continue tomorrow\"."
        case .eyeRest:
            return "\(settings.eyeRestMinutes) min on the screen without a \(Int(settings.lookAwaySecondsThatRestTheEyes))-s look away → \"look far away for \(Int(settings.lookAwaySecondsThatRestTheEyes)) seconds\"."
        case .tooClose:
            return "Closer than about \(Int(TrollWellbeingAssessment.tooCloseCentimeters)) cm for \(Int(settings.tooCloseSecondsBeforeNudge / 60)) min → \"lean back a little\"."
        case .dimLight:
            return "Dark picture for \(settings.dimLightMinutesBeforeNudge) min → \"turn on a light\"."
        case .coughing:
            return "\(settings.coughsBeforeWaterNudge) coughs or sneezes in 30 min, heard by the microphone (sound types only) → \"some water?\""
        case .welcomeBack:
            let awaySeconds = Int(settings.awaySecondsBeforeWelcomeBack)
            let awayText = awaySeconds < 60 ? "\(awaySeconds) s" : "\(awaySeconds / 60) min"
            return "Away over \(awayText) → greets you and reminds you where you left off."
        }
    }

    static func scenario(for careReason: TrollCareReason) -> TrollCareScenario {
        switch careReason {
        case .sittingTooLong: return .sittingBreak
        case .lookingTired: return .tired
        case .dozingOff: return .dozing
        case .lookingDownOften: return .phone
        case .distracted, .scattered: return .distracted
        case .stuck: return .stuck
        case .awayFromScreen: return .phone
        case .mealTime: return .meal
        case .lateNightStop: return .lateNight
        }
    }
}

/// A short spoken observation that needs no answer. The order is the
/// priority when several are due at once.
nonisolated enum TrollCareNudge: String, CaseIterable, Sendable {
    case tooCloseToScreen
    case eyeRest
    case dimLight
    case coughing

    var scenario: TrollCareScenario {
        switch self {
        case .tooCloseToScreen: return .tooClose
        case .eyeRest: return .eyeRest
        case .dimLight: return .dimLight
        case .coughing: return .coughing
        }
    }
}

/// What the "Try" button of a scenario plays: the same sentence and question
/// as the real thing, with example numbers. Nothing is recorded or started.
nonisolated enum TrollCareRehearsal: Equatable, Sendable {
    case question(TrollCareReason)
    case nudge(TrollCareNudge)
    case greeting(awaySeconds: Int)

    static func rehearsal(for careScenario: TrollCareScenario, settings: TrollWellbeingSettings) -> TrollCareRehearsal {
        switch careScenario {
        case .sittingBreak: return .question(.sittingTooLong(minutes: settings.sittingLimitMinutes))
        case .tired: return .question(.lookingTired(eyeClosures: settings.drowsyEpisodesBeforeTiredReminder, yawns: 1))
        case .dozing: return .question(.dozingOff(.microsleep))
        case .phone: return .question(.lookingDownOften(episodes: settings.lookingDownEpisodesBeforeFocusCheck))
        case .distracted: return .question(.distracted(minutes: settings.distractionMinutesBeforeCheck, ofLastMinutes: settings.distractionWindowMinutes, keyword: "youtube"))
        case .stuck: return .question(.stuck)
        case .meal: return .question(.mealTime(.lunch))
        case .lateNight: return .question(.lateNightStop(sawTiredness: true))
        case .eyeRest: return .nudge(.eyeRest)
        case .tooClose: return .nudge(.tooCloseToScreen)
        case .dimLight: return .nudge(.dimLight)
        case .coughing: return .nudge(.coughing)
        case .welcomeBack: return .greeting(awaySeconds: 180)
        }
    }
}

/// When Troll Care may speak although a conversation is open.
nonisolated enum TrollCareSpeakingPolicy {
    /// A conversation WITHOUT realtime voice keeps its microphone open for up
    /// to 3 minutes after "Hi Troll". If it is only waiting — nobody spoke for
    /// a while, nothing half-said, Troll neither speaking nor working, no
    /// question open — Troll Care may close it and speak. (On 2026-11-16 such
    /// a waiting conversation kept Troll Care silent when the user came back.)
    static func isConversationOnlyWaiting(
        secondsSinceLastSpeech: TimeInterval,
        quietSecondsNeeded: TimeInterval,
        hasHeardWordsInThisTurn: Bool,
        isTrollSpeakingOrThinking: Bool,
        hasOpenQuestion: Bool,
        hasActiveTask: Bool
    ) -> Bool {
        secondsSinceLastSpeech >= quietSecondsNeeded
            && !hasHeardWordsInThisTurn
            && !isTrollSpeakingOrThinking
            && !hasOpenQuestion
            && !hasActiveTask
    }
}

/// "Has this been true long enough?" — forgiving short gaps, because the
/// camera's numbers flicker around a limit and people glance away.
nonisolated struct TrollSustainedCondition: Equatable, Sendable {
    private(set) var heldSince: Date?
    private var lastTrueDate: Date?

    /// Returns how long the condition has held now (0 = it does not hold).
    mutating func update(isTrue: Bool, at date: Date, forgivenGapSeconds: TimeInterval) -> TimeInterval {
        // A gap longer than forgiven ends it — whether the condition was
        // seen false, or nothing was sampled at all (Mac asleep, camera off).
        if let lastTrueDate, date.timeIntervalSince(lastTrueDate) > forgivenGapSeconds {
            heldSince = nil
            self.lastTrueDate = nil
        }
        if isTrue {
            if heldSince == nil { heldSince = date }
            lastTrueDate = date
        }
        guard let heldSince else { return 0 }
        return date.timeIntervalSince(heldSince)
    }

    mutating func reset() {
        heldSince = nil
        lastTrueDate = nil
    }
}

/// How often each scenario happened today, kept on disk for the Troll Care
/// window. A new day starts from zero.
nonisolated struct TrollCareScenarioTally: Codable, Equatable, Sendable {
    private(set) var dayKey = ""
    private(set) var countsByScenario: [String: Int] = [:]
    private(set) var lastDatesByScenario: [String: Date] = [:]

    static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let dayComponents = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", dayComponents.year ?? 0, dayComponents.month ?? 0, dayComponents.day ?? 0)
    }

    mutating func record(_ careScenario: TrollCareScenario, at date: Date, calendar: Calendar = .current) {
        let todayKey = Self.dayKey(for: date, calendar: calendar)
        if dayKey != todayKey {
            dayKey = todayKey
            countsByScenario = [:]
            lastDatesByScenario = [:]
        }
        countsByScenario[careScenario.rawValue, default: 0] += 1
        lastDatesByScenario[careScenario.rawValue] = date
    }

    func count(for careScenario: TrollCareScenario, at date: Date, calendar: Calendar = .current) -> Int {
        guard dayKey == Self.dayKey(for: date, calendar: calendar) else { return 0 }
        return countsByScenario[careScenario.rawValue] ?? 0
    }

    func lastDate(for careScenario: TrollCareScenario, at date: Date, calendar: Calendar = .current) -> Date? {
        guard dayKey == Self.dayKey(for: date, calendar: calendar) else { return nil }
        return lastDatesByScenario[careScenario.rawValue]
    }
}

// MARK: - The break coach

nonisolated struct TrollWellbeingSettings: Equatable, Sendable {
    var sittingLimitMinutes = 30
    var snoozeMinutes = 10
    var postponeMinutesDuringMeeting = 5
    /// After this many "later"s in a row Troll stays quiet until a real break.
    var ignoredRemindersBeforeGoingQuiet = 3
    /// Without the camera, this much keyboard/mouse silence counts as a break.
    var idleSecondsThatCountAsBreakWithoutCamera: TimeInterval = 300
    /// With the camera: face gone (and no input) this long counts as a break.
    var awaySecondsThatCountAsBreakWithCamera: TimeInterval = 120
    var idleSecondsThatCountAsBreakWhenLocked: TimeInterval = 60
    var inputWithinSecondsMeansBack: TimeInterval = 10
    var inputWithinSecondsMeansPresent: TimeInterval = 60
    /// Tired signs (eye closure > 3 s, yawn) before Troll asks "are you
    /// tired?". The first one is only noted — a single long blink or one
    /// yawn is normal; the user asked for the question on the 2nd/3rd.
    var drowsyEpisodesBeforeTiredReminder = 2
    var tiredEpisodeWindowMinutes = 10
    /// Quiet time after a "you look tired" question, whatever the answer.
    var minutesBetweenTiredReminders = 5
    /// "No" means "I am not tired": believed for this long (was 5 min — on
    /// 2026-11-16 the question came three times in 35 minutes, each answered no).
    var minutesQuietAfterTiredNo = 20
    /// "…and you're yawning" is only said about a yawn this fresh.
    var secondsAYawnIsWorthMentioning: TimeInterval = 180
    /// An eye closure older than this is no longer asked about (Troll was busy then).
    var secondsAfterEyeClosureStillWorthAsking: TimeInterval = 60
    /// TrackerMode DROWSY_COOLDOWN_MS.
    var secondsBetweenDozingReminders: TimeInterval = 60
    /// A "fell asleep" moment Troll could not say right away is kept this
    /// long (on 2026-11-15 a 15 s closure during a task was simply dropped).
    var secondsToKeepUndeliveredDozing: TimeInterval = 120
    /// Safety net if an answer never comes back.
    var secondsToWaitForAnAnswer: TimeInterval = 120
    /// Camera on: face gone (and no input) this long = "stepped away" — shown
    /// at once, long before it counts as a break.
    var faceAwaySecondsBeforeSteppedAway: TimeInterval = 10
    /// Troll greets the user when they come back after at least this long.
    /// 30 s since 2026-11-16: the user stepped away for about half a minute
    /// (measured 55 s) and expected Troll to notice; a minute was too long.
    var awaySecondsBeforeWelcomeBack: TimeInterval = 30
    /// Head bowed this long with no keyboard/mouse = one "looking down"
    /// episode (phone, most often — people pick it up every 4–6 min).
    var lookingDownSecondsForEpisode: TimeInterval = 15
    var lookingDownEpisodesBeforeFocusCheck = 2
    var lookingDownEpisodeWindowMinutes = 15
    var minutesBetweenFocusChecks = 15
    /// "Distracted": this much of the last window in YouTube, Netflix,
    /// social media… (TrackerMode's distraction keywords) and still there.
    var distractionWindowMinutes = 15
    var distractionMinutesBeforeCheck = 10
    var minutesBetweenDistractionChecks = 30
    /// After "no" (the user is resting on purpose) Troll stops asking this long.
    var minutesQuietAfterDistractionNo = 60
    /// 20-20-20 (American Academy of Ophthalmology): every 20 minutes look
    /// at something far away for 20 seconds.
    var eyeRestMinutes = 20
    var lookAwaySecondsThatRestTheEyes: TimeInterval = 20
    /// No eye-rest sentence when the break question is this close: the
    /// break rests the eyes too.
    var eyeRestSkippedMinutesBeforeBreakQuestion = 5
    /// The distance is an estimate, so it has to say "too close" for a
    /// while (short flickers above the limit are forgiven).
    var tooCloseSecondsBeforeNudge: TimeInterval = 120
    var tooCloseForgivenGapSeconds: TimeInterval = 15
    var minutesBetweenTooCloseNudges = 20
    var dimLightMinutesBeforeNudge = 10
    var dimLightForgivenGapSeconds: TimeInterval = 60
    var minutesBetweenDimLightNudges = 120
    /// So Troll does not nag: never two gentle sentences closer than this,
    /// and none right after a question.
    var minutesBetweenNudges = 10
    var quietMinutesAfterAQuestionBeforeNudges = 5
    /// Deep focus: break / meal questions and gentle sentences wait for a
    /// breakpoint (app switch, pause, coming back) — but never longer than
    /// this, or a two-hour stretch would never get an eye rest.
    var maximumFocusHoldMinutes = 10
    /// In the middle of typing (not yet deep focus) the wait is short.
    var maximumTypingHoldSeconds: TimeInterval = 60
    /// A gentle reminder is first shown silently in the pill; Troll says it
    /// out loud only if nothing changed this long after.
    var secondsAfterSilentNoticeBeforeSpeaking: TimeInterval = 120
    /// Stuck: the "stuck" degree (TrollStuckEstimator) held this long → offer help.
    var stuckMinutesBeforeOffer = 4
    var minutesBetweenStuckOffers = 45
    var minutesQuietAfterStuckNo = 60
    /// Scattered: jumping between many windows (TrollWindowSwitchingAnalyzer) this long.
    var scatteredMinutesBeforeCheck = 5
    /// At the desk, looking away from the screen with the hands still.
    var awayFromScreenMinutesBeforeCheck = 5
    var handsStillSecondsForAwayFromScreen: TimeInterval = 30
    var minutesBetweenAwayFromScreenChecks = 30
    var minutesQuietAfterAwayFromScreenNo = 60
    /// Coughs and sneezes heard in half an hour before "some water?".
    var coughsBeforeWaterNudge = 6
    var minutesBetweenCoughingNudges = 120
    /// When late night starts — from the user's own day rhythm (TrollDayRhythm), 21:00–23:00.
    var lateNightStartMinute = TrollDayRhythm.defaultLateNightStartMinute
    /// Scenarios the user switched off in the Troll Care window.
    var disabledScenarios: Set<TrollCareScenario> = []
}

nonisolated struct TrollWellbeingSample: Sendable {
    let date: Date
    let secondsSinceLastKeyboardOrMouseInput: TimeInterval
    let isScreenLocked: Bool
    /// nil while the camera is off or has no fresh frame.
    let isFaceVisible: Bool?
    /// Drowsiness levels the camera newly reached since the previous sample.
    let newDrowsinessLevels: [TrollDrowsinessLevel]
    /// False during meetings and while Troll is listening, talking or working.
    let canInterruptNow: Bool
    /// Yawns the camera recognised since the previous sample.
    var newYawns = 0
    /// How long the head has been bowed right now (0 = not bowed / no camera).
    var lookingDownSeconds: TimeInterval = 0
    /// For "fell asleep" only: may Troll speak even while it works on a task?
    /// nil = same as canInterruptNow.
    var canInterruptForUrgentCheck: Bool? = nil
    /// Camera: the face is in view and not turned aside — the eyes are on
    /// the screen. nil = camera off or no fresh frame.
    var isFacingScreen: Bool? = nil
    /// Camera: the estimated distance says "too close" right now.
    var isTooCloseToScreen = false
    /// Camera: the picture is dark right now.
    var isLightLow = false
    /// Time of the last `distractionWindowMinutes` spent in distraction windows.
    var distractionSecondsInWindow: TimeInterval = 0
    /// The distraction keyword of the window in front NOW (nil = not a distraction).
    var distractionKeywordInFront: String? = nil
    /// Same app, hands busy, for minutes (TrollDeepFocusDetector).
    var isInDeepFocus = false
    /// A key was pressed in the last seconds.
    var isTypingNow = false
    /// App switch, a pause, or just back at the desk: a sentence costs least now.
    var isAtBreakpoint = false
    /// Typing got slower and needed more corrections than usual (TrollTypingFatigueAnalyzer).
    var newTypingFatigueSigns = 0
    /// The meal Troll should ask about now (TrollMealTracker), nil = none.
    var dueMeal: TrollMeal? = nil
    /// Window switching of the last ten minutes (TrollWindowSwitchingAnalyzer).
    var scatteredDegree: Double = 0
    var switchesInTenMinutes = 0
    var placesInTenMinutes = 0
    /// TrollStuckEstimator, 0…1.
    var stuckDegree: Double = 0
    /// Camera: the face is there but not looking at the screen (head down or
    /// turned aside). Combined with still hands this is phone, paper or thinking.
    var isLookingAwayFromScreen = false
    /// Microphone (sound types only): coughs and sneezes in the last half hour.
    var coughsInHalfAnHour = 0
    /// Camera: Apple's built-in classifier saw a phone in the last 30 s
    /// (TrollPhoneEvidence) — one head-down episode is then enough to ask.
    var isPhoneSeenRecently = false
}

nonisolated enum TrollCareReason: Equatable, Sendable {
    case sittingTooLong(minutes: Int)
    /// Tired signs in the last 10 minutes → offer a short nap.
    case lookingTired(eyeClosures: Int, yawns: Int, typingSigns: Int = 0)
    case dozingOff(TrollDrowsinessLevel)
    /// Head bowed (phone) several times → "are you still focused?" — once is
    /// enough when the camera actually saw a phone (`phoneSeen`).
    case lookingDownOften(episodes: Int, phoneSeen: Bool = false)
    /// Late at night, tired or drifting, nothing else planned → "continue tomorrow".
    case lateNightStop(sawTiredness: Bool)
    /// Most of the last minutes in a distraction window, and still there → "back to work?"
    case distracted(minutes: Int, ofLastMinutes: Int, keyword: String?)
    /// Still at the desk well past the usual meal time → "have you eaten?"
    case mealTime(TrollMeal)
    /// Jumping between many windows for a while → "back to work?"
    case scattered(switches: Int, places: Int)
    /// Searching for help and going back and forth → "want me to help?"
    case stuck
    /// At the desk, looking away from the screen with still hands → "on your phone?"
    case awayFromScreen(minutes: Int)
}

nonisolated enum TrollWellbeingEvent: Equatable, Sendable {
    case breakStarted
    case breakEnded(awayMinutes: Int)
    case careReminderDue(TrollCareReason)
    /// Camera: the face has been gone for 10 s with no keyboard/mouse.
    case userSteppedAway
    /// The face (or keyboard/mouse) is back after a step-away.
    case userCameBack(awaySeconds: Int)
    /// The nap the user accepted is over: time to wake them.
    case napOver
    /// A gentle reminder, first step: shown silently in the pill.
    case careNoticeDue(TrollCareNudge)
    /// The user did what the silent notice asked — nothing needs to be said.
    case careNoticeHeeded(TrollCareNudge)
    /// A gentle sentence said out loud: the silent notice changed nothing.
    case careNudgeDue(TrollCareNudge)
}

nonisolated struct TrollWellbeingCoach {
    var settings: TrollWellbeingSettings
    private(set) var sittingSince: Date?
    private(set) var breakStartDate: Date?
    private var faceAwaySince: Date?
    /// Set while the user has stepped away from the camera.
    private(set) var steppedAwaySince: Date?
    private var snoozedUntil: Date?
    private(set) var ignoredRemindersInARow = 0
    private var reminderAwaitingAnswerSince: Date?
    private var drowsyEpisodeDates: [Date] = []
    private var lastTiredReminderDate: Date?
    private var tiredChecksMutedUntil: Date?
    private var lastDozingReminderDate: Date?
    private var undeliveredDozing: (level: TrollDrowsinessLevel, date: Date)?
    private var yawnDates: [Date] = []
    private var lookingDownEpisodeDates: [Date] = []
    private var isInLookingDownEpisode = false
    private var lastFocusCheckDate: Date?
    private var lastDistractionCheckDate: Date?
    private var distractionChecksMutedUntil: Date?
    private var scatteredCondition = TrollSustainedCondition()
    private var stuckCondition = TrollSustainedCondition()
    private var awayFromScreenCondition = TrollSustainedCondition()
    private var lastStuckOfferDate: Date?
    private var stuckOffersMutedUntil: Date?
    private var lastAwayFromScreenCheckDate: Date?
    private var awayFromScreenChecksMutedUntil: Date?
    private var screenGaze = TrollSustainedCondition()
    private var tooCloseToScreen = TrollSustainedCondition()
    private var dimLight = TrollSustainedCondition()
    private var lastNudgeDate: Date?
    private var lastNudgeDatesByNudge: [TrollCareNudge: Date] = [:]
    /// The gentle reminder that is showing silently and may still be said.
    private var pendingSilentNotice: (nudge: TrollCareNudge, date: Date)?
    private var typingFatigueDates: [Date] = []
    /// Since when a due question or sentence has been waiting for a breakpoint.
    private(set) var focusHoldSince: Date?
    private var lastCareQuestionDate: Date?
    /// Set while the user takes the nap Troll offered.
    private(set) var napEndDate: Date?

    init(settings: TrollWellbeingSettings = TrollWellbeingSettings()) {
        self.settings = settings
    }

    var isOnBreak: Bool { breakStartDate != nil }
    var isWaitingForAnAnswer: Bool { reminderAwaitingAnswerSince != nil }

    func sittingMinutes(at date: Date) -> Int {
        guard let sittingSince else { return 0 }
        return max(0, Int(date.timeIntervalSince(sittingSince) / 60))
    }

    func drowsyEpisodeCount(at date: Date) -> Int {
        drowsyEpisodeDates.filter { date.timeIntervalSince($0) <= Double(settings.tiredEpisodeWindowMinutes) * 60 }.count
    }

    func yawnCount(at date: Date) -> Int {
        yawnDates.filter { date.timeIntervalSince($0) <= Double(settings.tiredEpisodeWindowMinutes) * 60 }.count
    }

    func lookingDownEpisodeCount(at date: Date) -> Int {
        lookingDownEpisodeDates.filter { date.timeIntervalSince($0) <= Double(settings.lookingDownEpisodeWindowMinutes) * 60 }.count
    }

    var isNapping: Bool { napEndDate != nil }

    /// The user paused break reminders (tired / phone / night checks go on).
    var isSittingReminderPaused = false

    func sittingSeconds(at date: Date) -> TimeInterval {
        guard let sittingSince else { return 0 }
        return max(0, date.timeIntervalSince(sittingSince))
    }

    /// When the next "time for a break" question is due — for the countdown.
    /// nil while away, napping, paused, or quiet after three "later"s.
    func nextSittingReminderDate() -> Date? {
        guard let sittingSince, !isOnBreak, !isNapping, !isSittingReminderPaused, isEnabled(.sittingBreak),
              ignoredRemindersInARow < settings.ignoredRemindersBeforeGoingQuiet else { return nil }
        let limitDate = sittingSince.addingTimeInterval(Double(settings.sittingLimitMinutes) * 60)
        guard let snoozedUntil else { return limitDate }
        return max(limitDate, snoozedUntil)
    }

    mutating func ingest(_ sample: TrollWellbeingSample) -> [TrollWellbeingEvent] {
        let presenceEvents = updatePresence(sample)
        let careEvents = ingestBreaksAndReminders(sample)
        let isQuestionAsked = careEvents.contains { careEvent in
            if case .careReminderDue = careEvent { return true }
            return false
        }
        if isQuestionAsked { lastCareQuestionDate = sample.date }
        return presenceEvents + careEvents
    }

    func isEnabled(_ careScenario: TrollCareScenario) -> Bool {
        !settings.disabledScenarios.contains(careScenario)
    }

    /// True once three "later"s in a row made Troll stop asking about breaks.
    var isQuietAboutBreaks: Bool {
        ignoredRemindersInARow >= settings.ignoredRemindersBeforeGoingQuiet
    }

    /// For questions and sentences that can wait (break, meal, gentle
    /// reminders): not in the middle of deep focus or of typing — they wait
    /// for the next breakpoint, at most `maximumFocusHoldMinutes`.
    /// Call only when the thing is otherwise due: the wait starts then.
    private mutating func mayDeliverNowOrHoldForFocus(_ sample: TrollWellbeingSample) -> Bool {
        let isUserInTheMiddleOfSomething = sample.isInDeepFocus || sample.isTypingNow
        guard isUserInTheMiddleOfSomething, !sample.isAtBreakpoint else {
            focusHoldSince = nil
            return true
        }
        let holdStartDate = focusHoldSince ?? sample.date
        focusHoldSince = holdStartDate
        let longestHoldSeconds = sample.isInDeepFocus ? Double(settings.maximumFocusHoldMinutes) * 60 : settings.maximumTypingHoldSeconds
        guard sample.date.timeIntervalSince(holdStartDate) >= longestHoldSeconds else { return false }
        focusHoldSince = nil
        return true
    }

    /// For the Troll Care window: minutes the eyes have been on the screen.
    func screenGazeMinutes(at date: Date) -> Int {
        guard let gazeSince = screenGaze.heldSince else { return 0 }
        return max(0, Int(date.timeIntervalSince(gazeSince) / 60))
    }

    /// Stepping away and coming back, seen within seconds (not minutes) so
    /// the user can tell Troll noticed.
    private mutating func updatePresence(_ sample: TrollWellbeingSample) -> [TrollWellbeingEvent] {
        let idleSeconds = sample.secondsSinceLastKeyboardOrMouseInput
        if sample.isFaceVisible == false {
            if faceAwaySince == nil { faceAwaySince = sample.date }
        } else {
            faceAwaySince = nil
        }
        if let steppedAwaySince {
            // Back: the face is seen again, or (camera off/locked) someone types.
            let isBack = sample.isFaceVisible == true
                || (sample.isFaceVisible == nil && !sample.isScreenLocked && idleSeconds < settings.inputWithinSecondsMeansBack)
            guard isBack else { return [] }
            self.steppedAwaySince = nil
            return [.userCameBack(awaySeconds: max(0, Int(sample.date.timeIntervalSince(steppedAwaySince))))]
        }
        if sample.isFaceVisible == false,
           let faceAwaySince,
           sample.date.timeIntervalSince(faceAwaySince) >= settings.faceAwaySecondsBeforeSteppedAway,
           idleSeconds >= settings.faceAwaySecondsBeforeSteppedAway {
            steppedAwaySince = faceAwaySince
            return [.userSteppedAway]
        }
        return []
    }

    private mutating func ingestBreaksAndReminders(_ sample: TrollWellbeingSample) -> [TrollWellbeingEvent] {
        let idleSeconds = sample.secondsSinceLastKeyboardOrMouseInput

        // A nap is a break that happens at the desk: closed eyes are expected,
        // so nothing is judged until it is over.
        if let napEndDate {
            guard sample.date >= napEndDate else { return [] }
            self.napEndDate = nil
            resetAfterRest(at: sample.date)
            return [.napOver]
        }

        if let breakStartDate {
            let isBack = !sample.isScreenLocked
                && (idleSeconds < settings.inputWithinSecondsMeansBack || sample.isFaceVisible == true)
            guard isBack else { return [] }
            self.breakStartDate = nil
            resetAfterRest(at: sample.date)
            return [.breakEnded(awayMinutes: max(0, Int(sample.date.timeIntervalSince(breakStartDate) / 60)))]
        }

        if let awayStartDate = breakStartDateIfAwayLongEnough(sample) {
            breakStartDate = awayStartDate
            sittingSince = nil
            reminderAwaitingAnswerSince = nil
            screenGaze.reset()
            tooCloseToScreen.reset()
            pendingSilentNotice = nil
            focusHoldSince = nil
            return [.breakStarted]
        }

        if sittingSince == nil { sittingSince = sample.date }

        // Eyes on the screen (20-20-20), leaning in, dark room: followed on
        // every sample, also while Troll may not speak.
        // (No fresh camera frame counts like a glance away: forgiven for 20 s.)
        let screenGazeSeconds = screenGaze.update(isTrue: sample.isFacingScreen == true, at: sample.date, forgivenGapSeconds: settings.lookAwaySecondsThatRestTheEyes)
        let tooCloseSeconds = tooCloseToScreen.update(isTrue: sample.isTooCloseToScreen, at: sample.date, forgivenGapSeconds: settings.tooCloseForgivenGapSeconds)
        let dimLightSeconds = dimLight.update(isTrue: sample.isLightLow, at: sample.date, forgivenGapSeconds: settings.dimLightForgivenGapSeconds)
        // Attention patterns: scattered, stuck, away from the screen with still hands.
        let scatteredSeconds = scatteredCondition.update(isTrue: sample.scatteredDegree >= TrollWindowSwitchingAnalyzer.scatteredFromDegree, at: sample.date, forgivenGapSeconds: 60)
        let stuckSeconds = stuckCondition.update(isTrue: sample.stuckDegree >= TrollStuckEstimator.stuckFromDegree, at: sample.date, forgivenGapSeconds: 60)
        let awayFromScreenSeconds = awayFromScreenCondition.update(
            isTrue: sample.isLookingAwayFromScreen && idleSeconds >= settings.handsStillSecondsForAwayFromScreen,
            at: sample.date,
            forgivenGapSeconds: 20
        )

        // Tired signs: eye closures over 3 s and yawns count the same.
        for newDrowsinessLevel in sample.newDrowsinessLevels where newDrowsinessLevel == .drowsy {
            drowsyEpisodeDates.append(sample.date)
        }
        for _ in 0..<max(0, sample.newYawns) {
            yawnDates.append(sample.date)
        }
        for _ in 0..<max(0, sample.newTypingFatigueSigns) {
            typingFatigueDates.append(sample.date)
        }
        typingFatigueDates.removeAll { sample.date.timeIntervalSince($0) > Double(settings.tiredEpisodeWindowMinutes) * 60 }
        drowsyEpisodeDates.removeAll { sample.date.timeIntervalSince($0) > Double(settings.tiredEpisodeWindowMinutes) * 60 }
        yawnDates.removeAll { sample.date.timeIntervalSince($0) > Double(settings.tiredEpisodeWindowMinutes) * 60 }

        // Looking down: one episode per continuous stretch of 15 s with the
        // hands off the keyboard and mouse (typing while looking at the keys is work).
        if sample.lookingDownSeconds >= settings.lookingDownSecondsForEpisode,
           idleSeconds >= settings.lookingDownSecondsForEpisode,
           !isInLookingDownEpisode {
            isInLookingDownEpisode = true
            lookingDownEpisodeDates.append(sample.date)
        } else if sample.lookingDownSeconds == 0 {
            isInLookingDownEpisode = false
        }
        lookingDownEpisodeDates.removeAll { sample.date.timeIntervalSince($0) > Double(settings.lookingDownEpisodeWindowMinutes) * 60 }

        if let reminderAwaitingAnswerSince {
            guard sample.date.timeIntervalSince(reminderAwaitingAnswerSince) > settings.secondsToWaitForAnAnswer else { return [] }
            recordReminderAnswer(acceptedBreak: false, at: sample.date)
        }

        let isUserPresent = !sample.isScreenLocked
            && (idleSeconds < settings.inputWithinSecondsMeansPresent || sample.isFaceVisible == true)

        // Fell asleep: kept until it can be said (up to 2 min), and allowed
        // to interrupt Troll's own work — it is the one check that matters most.
        if let newestDozingLevel = sample.newDrowsinessLevels.filter({ $0 >= .microsleep }).max(),
           newestDozingLevel >= (undeliveredDozing?.level ?? .none) {
            undeliveredDozing = (newestDozingLevel, sample.date)
        }
        if let pendingDozing = undeliveredDozing,
           sample.date.timeIntervalSince(pendingDozing.date) > settings.secondsToKeepUndeliveredDozing {
            undeliveredDozing = nil
        }
        let canInterruptUrgently = sample.canInterruptForUrgentCheck ?? sample.canInterruptNow
        if let pendingDozing = undeliveredDozing,
           isEnabled(.dozing),
           canInterruptUrgently, isUserPresent,
           lastDozingReminderDate.map({ sample.date.timeIntervalSince($0) >= settings.secondsBetweenDozingReminders }) ?? true {
            undeliveredDozing = nil
            lastDozingReminderDate = sample.date
            reminderAwaitingAnswerSince = sample.date
            return [.careReminderDue(.dozingOff(pendingDozing.level))]
        }

        guard sample.canInterruptNow, isUserPresent else { return [] }

        // Tired signs of the last 10 minutes not yet asked about; the newest
        // must be fresh (Troll may have been busy when an older one happened).
        let unaskedTiredSignDates = (drowsyEpisodeDates + yawnDates + typingFatigueDates).filter { tiredSignDate in
            lastTiredReminderDate.map { tiredSignDate > $0 } ?? true
        }
        if isEnabled(.tired),
           unaskedTiredSignDates.count >= settings.drowsyEpisodesBeforeTiredReminder,
           let newestTiredSignDate = unaskedTiredSignDates.max(),
           sample.date.timeIntervalSince(newestTiredSignDate) <= settings.secondsAfterEyeClosureStillWorthAsking,
           lastTiredReminderDate.map({ sample.date.timeIntervalSince($0) >= Double(settings.minutesBetweenTiredReminders) * 60 }) ?? true,
           tiredChecksMutedUntil.map({ sample.date >= $0 }) ?? true {
            lastTiredReminderDate = sample.date
            reminderAwaitingAnswerSince = sample.date
            let freshYawnCount = yawnDates.filter { sample.date.timeIntervalSince($0) <= settings.secondsAYawnIsWorthMentioning }.count
            return [.careReminderDue(.lookingTired(eyeClosures: drowsyEpisodeDates.count, yawns: freshYawnCount, typingSigns: typingFatigueDates.count))]
        }

        let unaskedLookingDownDates = lookingDownEpisodeDates.filter { episodeDate in
            lastFocusCheckDate.map { episodeDate > $0 } ?? true
        }
        // A phone the camera actually saw needs one episode, not two.
        let lookingDownEpisodesNeeded = sample.isPhoneSeenRecently ? 1 : settings.lookingDownEpisodesBeforeFocusCheck
        if isEnabled(.phone),
           unaskedLookingDownDates.count >= lookingDownEpisodesNeeded,
           let newestLookingDownDate = unaskedLookingDownDates.max(),
           sample.date.timeIntervalSince(newestLookingDownDate) <= settings.secondsAfterEyeClosureStillWorthAsking,
           lastFocusCheckDate.map({ sample.date.timeIntervalSince($0) >= Double(settings.minutesBetweenFocusChecks) * 60 }) ?? true {
            lastFocusCheckDate = sample.date
            reminderAwaitingAnswerSince = sample.date
            return [.careReminderDue(.lookingDownOften(episodes: lookingDownEpisodeDates.count, phoneSeen: sample.isPhoneSeenRecently))]
        }

        if isEnabled(.phone),
           awayFromScreenSeconds >= Double(settings.awayFromScreenMinutesBeforeCheck) * 60,
           lastAwayFromScreenCheckDate.map({ sample.date.timeIntervalSince($0) >= Double(settings.minutesBetweenAwayFromScreenChecks) * 60 }) ?? true,
           awayFromScreenChecksMutedUntil.map({ sample.date >= $0 }) ?? true {
            lastAwayFromScreenCheckDate = sample.date
            reminderAwaitingAnswerSince = sample.date
            return [.careReminderDue(.awayFromScreen(minutes: Int(awayFromScreenSeconds / 60)))]
        }

        // Drifting: most of the last minutes in distraction windows, and
        // still on one now (not asked once the user is back at work).
        if isEnabled(.distracted),
           let distractionKeywordInFront = sample.distractionKeywordInFront,
           sample.distractionSecondsInWindow >= Double(settings.distractionMinutesBeforeCheck) * 60,
           lastDistractionCheckDate.map({ sample.date.timeIntervalSince($0) >= Double(settings.minutesBetweenDistractionChecks) * 60 }) ?? true,
           distractionChecksMutedUntil.map({ sample.date >= $0 }) ?? true {
            lastDistractionCheckDate = sample.date
            reminderAwaitingAnswerSince = sample.date
            return [.careReminderDue(.distracted(
                minutes: Int(sample.distractionSecondsInWindow / 60),
                ofLastMinutes: settings.distractionWindowMinutes,
                keyword: distractionKeywordInFront
            ))]
        }
        if isEnabled(.distracted),
           scatteredSeconds >= Double(settings.scatteredMinutesBeforeCheck) * 60,
           lastDistractionCheckDate.map({ sample.date.timeIntervalSince($0) >= Double(settings.minutesBetweenDistractionChecks) * 60 }) ?? true,
           distractionChecksMutedUntil.map({ sample.date >= $0 }) ?? true {
            lastDistractionCheckDate = sample.date
            reminderAwaitingAnswerSince = sample.date
            return [.careReminderDue(.scattered(switches: sample.switchesInTenMinutes, places: sample.placesInTenMinutes))]
        }

        // Stuck: offer help (the care side handing over to the action side).
        if isEnabled(.stuck),
           stuckSeconds >= Double(settings.stuckMinutesBeforeOffer) * 60,
           lastStuckOfferDate.map({ sample.date.timeIntervalSince($0) >= Double(settings.minutesBetweenStuckOffers) * 60 }) ?? true,
           stuckOffersMutedUntil.map({ sample.date >= $0 }) ?? true {
            lastStuckOfferDate = sample.date
            reminderAwaitingAnswerSince = sample.date
            return [.careReminderDue(.stuck)]
        }

        if isEnabled(.meal), let dueMeal = sample.dueMeal, mayDeliverNowOrHoldForFocus(sample) {
            reminderAwaitingAnswerSince = sample.date
            return [.careReminderDue(.mealTime(dueMeal))]
        }

        let currentSittingMinutes = sittingMinutes(at: sample.date)
        let isSnoozed = snoozedUntil.map { sample.date < $0 } ?? false
        if isEnabled(.sittingBreak),
           currentSittingMinutes >= settings.sittingLimitMinutes,
           !isSnoozed,
           !isSittingReminderPaused,
           ignoredRemindersInARow < settings.ignoredRemindersBeforeGoingQuiet,
           mayDeliverNowOrHoldForFocus(sample) {
            reminderAwaitingAnswerSince = sample.date
            return [.careReminderDue(.sittingTooLong(minutes: currentSittingMinutes))]
        }

        if let gentleReminderEvent = nextGentleReminderEvent(sample, screenGazeSeconds: screenGazeSeconds, tooCloseSeconds: tooCloseSeconds, dimLightSeconds: dimLightSeconds) {
            return [gentleReminderEvent]
        }
        return []
    }

    /// Gentle reminders come last and rarely: never two within
    /// `minutesBetweenNudges`, none right after a question, one at a time —
    /// and in two steps (like a car's driver monitor): first a silent notice
    /// in the pill; only if nothing changed two minutes later, Troll says it.
    private mutating func nextGentleReminderEvent(_ sample: TrollWellbeingSample, screenGazeSeconds: TimeInterval, tooCloseSeconds: TimeInterval, dimLightSeconds: TimeInterval) -> TrollWellbeingEvent? {
        let date = sample.date
        func isStillTrue(_ careNudge: TrollCareNudge) -> Bool {
            switch careNudge {
            case .eyeRest: return screenGazeSeconds >= Double(settings.eyeRestMinutes) * 60
            case .tooCloseToScreen: return tooCloseSeconds >= settings.tooCloseSecondsBeforeNudge
            case .dimLight: return dimLightSeconds >= Double(settings.dimLightMinutesBeforeNudge) * 60
            case .coughing: return sample.coughsInHalfAnHour >= settings.coughsBeforeWaterNudge
            }
        }
        let isBreakQuestionDueSoon = nextSittingReminderDate().map {
            $0.timeIntervalSince(date) < Double(settings.eyeRestSkippedMinutesBeforeBreakQuestion) * 60
        } ?? false

        // Step 2: a notice is showing.
        if let silentNotice = pendingSilentNotice {
            guard isEnabled(silentNotice.nudge.scenario) else {
                pendingSilentNotice = nil
                return nil
            }
            if !isStillTrue(silentNotice.nudge) {
                pendingSilentNotice = nil
                return .careNoticeHeeded(silentNotice.nudge)
            }
            // The break question is about to come: it rests the eyes too.
            if silentNotice.nudge == .eyeRest, isBreakQuestionDueSoon {
                pendingSilentNotice = nil
                return nil
            }
            guard date.timeIntervalSince(silentNotice.date) >= settings.secondsAfterSilentNoticeBeforeSpeaking,
                  mayDeliverNowOrHoldForFocus(sample) else { return nil }
            pendingSilentNotice = nil
            lastNudgeDate = date
            lastNudgeDatesByNudge[silentNotice.nudge] = date
            switch silentNotice.nudge {
            case .eyeRest: screenGaze.reset()           // the next 20 minutes start now
            case .tooCloseToScreen: tooCloseToScreen.reset()
            case .dimLight, .coughing: break
            }
            return .careNudgeDue(silentNotice.nudge)
        }

        // Step 1: is a new one due?
        if let lastNudgeDate, date.timeIntervalSince(lastNudgeDate) < Double(settings.minutesBetweenNudges) * 60 { return nil }
        if let lastCareQuestionDate, date.timeIntervalSince(lastCareQuestionDate) < Double(settings.quietMinutesAfterAQuestionBeforeNudges) * 60 { return nil }

        func isAllowedAgain(_ careNudge: TrollCareNudge, afterMinutes: Int) -> Bool {
            lastNudgeDatesByNudge[careNudge].map { date.timeIntervalSince($0) >= Double(afterMinutes) * 60 } ?? true
        }

        let dueNudge: TrollCareNudge
        if isEnabled(.tooClose),
           isStillTrue(.tooCloseToScreen),
           isAllowedAgain(.tooCloseToScreen, afterMinutes: settings.minutesBetweenTooCloseNudges) {
            dueNudge = .tooCloseToScreen
        } else if isEnabled(.eyeRest),
                  isStillTrue(.eyeRest),
                  !isBreakQuestionDueSoon {
            dueNudge = .eyeRest
        } else if isEnabled(.dimLight),
                  isStillTrue(.dimLight),
                  isAllowedAgain(.dimLight, afterMinutes: settings.minutesBetweenDimLightNudges) {
            dueNudge = .dimLight
        } else if isEnabled(.coughing),
                  isStillTrue(.coughing),
                  isAllowedAgain(.coughing, afterMinutes: settings.minutesBetweenCoughingNudges) {
            dueNudge = .coughing
        } else {
            return nil
        }
        guard mayDeliverNowOrHoldForFocus(sample) else { return nil }
        lastNudgeDate = date
        lastNudgeDatesByNudge[dueNudge] = date
        pendingSilentNotice = (dueNudge, date)
        return .careNoticeDue(dueNudge)
    }

    /// The user said they were not asleep / not tired: the tired signs of
    /// the last minutes were wrong and are dropped, and no tired question
    /// comes for a while. (A new real "fell asleep" is still asked.)
    mutating func forgetTiredSigns(at date: Date) {
        drowsyEpisodeDates = []
        yawnDates = []
        typingFatigueDates = []
        undeliveredDozing = nil
        muteTiredChecks(at: date)
    }

    /// "No, I'm fine" to "want me to help?" — Troll stops offering for an hour.
    mutating func muteStuckOffers(at date: Date) {
        stuckOffersMutedUntil = date.addingTimeInterval(Double(settings.minutesQuietAfterStuckNo) * 60)
    }

    /// "No, I'm working (on paper, thinking)" to "on your phone?" — believed for an hour.
    mutating func muteAwayFromScreenChecks(at date: Date) {
        awayFromScreenChecksMutedUntil = date.addingTimeInterval(Double(settings.minutesQuietAfterAwayFromScreenNo) * 60)
        awayFromScreenCondition.reset()
    }

    /// The user answered "no" to "are you tired?" — believed for a while.
    /// (Falling asleep is a different check and is never muted.)
    mutating func muteTiredChecks(at date: Date) {
        tiredChecksMutedUntil = date.addingTimeInterval(Double(settings.minutesQuietAfterTiredNo) * 60)
    }

    /// The user answered "no" to "back to work?" — they are resting on
    /// purpose, so Troll stops asking for a while.
    mutating func muteDistractionChecks(at date: Date) {
        distractionChecksMutedUntil = date.addingTimeInterval(Double(settings.minutesQuietAfterDistractionNo) * 60)
    }

    /// Yes → wait a snooze before reminding again (in case they don't get up).
    /// No / no answer → snooze, and count it towards going quiet.
    mutating func recordReminderAnswer(acceptedBreak: Bool, at date: Date) {
        // A "no" arriving after the safety net already counted this reminder
        // as ignored must not count it twice.
        if !acceptedBreak && reminderAwaitingAnswerSince == nil { return }
        reminderAwaitingAnswerSince = nil
        snoozedUntil = date.addingTimeInterval(Double(settings.snoozeMinutes) * 60)
        ignoredRemindersInARow = acceptedBreak ? 0 : ignoredRemindersInARow + 1
    }

    /// A question that is not about a break (tired "no", "still focused?"):
    /// close it without snoozing the sitting reminder or counting it ignored.
    mutating func finishCheck() {
        reminderAwaitingAnswerSince = nil
    }

    /// The user said yes to a nap: nothing is judged until it ends, then
    /// `.napOver` comes and the sitting time starts again.
    mutating func startNap(at date: Date, minutes: Int) {
        reminderAwaitingAnswerSince = nil
        napEndDate = date.addingTimeInterval(Double(max(1, minutes)) * 60)
    }

    private mutating func resetAfterRest(at date: Date) {
        sittingSince = date
        snoozedUntil = nil
        ignoredRemindersInARow = 0
        reminderAwaitingAnswerSince = nil
        drowsyEpisodeDates = []
        yawnDates = []
        lookingDownEpisodeDates = []
        undeliveredDozing = nil
        screenGaze.reset()
        tooCloseToScreen.reset()
        pendingSilentNotice = nil
        typingFatigueDates = []
        focusHoldSince = nil
    }

    /// The "+5 min" / "+15 min" buttons of the side bar: the break question
    /// comes that much later than it would have (counted from now if it was
    /// already due). Not an ignored reminder — the user decided.
    mutating func postponeBreakQuestion(byMinutes minutes: Int, at date: Date) {
        let wouldHaveComeAt = max(nextSittingReminderDate() ?? date, date)
        reminderAwaitingAnswerSince = nil
        snoozedUntil = wouldHaveComeAt.addingTimeInterval(Double(max(1, minutes)) * 60)
    }

    /// A due reminder could not be said (meeting, Troll became busy): try
    /// again a little later without counting it as ignored.
    mutating func postponeReminder(at date: Date) {
        reminderAwaitingAnswerSince = nil
        snoozedUntil = date.addingTimeInterval(Double(settings.postponeMinutesDuringMeeting) * 60)
    }

    private func breakStartDateIfAwayLongEnough(_ sample: TrollWellbeingSample) -> Date? {
        let idleSeconds = sample.secondsSinceLastKeyboardOrMouseInput
        if sample.isScreenLocked {
            guard idleSeconds >= settings.idleSecondsThatCountAsBreakWhenLocked else { return nil }
            return sample.date.addingTimeInterval(-idleSeconds)
        }
        if sample.isFaceVisible != nil {
            // Camera on: sitting still in front of a video is NOT a break.
            guard let faceAwaySince,
                  sample.date.timeIntervalSince(faceAwaySince) >= settings.awaySecondsThatCountAsBreakWithCamera,
                  idleSeconds >= settings.awaySecondsThatCountAsBreakWithCamera else { return nil }
            return faceAwaySince
        }
        guard idleSeconds >= settings.idleSecondsThatCountAsBreakWithoutCamera else { return nil }
        return sample.date.addingTimeInterval(-idleSeconds)
    }
}

// MARK: - What Troll says

nonisolated enum TrollCareMessageWriter {
    static let maximumSpokenCharacters = 300

    static func reasonDescription(_ careReason: TrollCareReason) -> String {
        switch careReason {
        case .sittingTooLong(let minutes):
            return "The user has been at the computer for \(minutes) minutes without a break."
        case .lookingTired(let eyeClosures, let yawns, let typingSigns):
            return "In the last 10 minutes the camera saw the user's eyes stay closed for more than 3 seconds \(eyeClosures) time(s) and \(yawns) yawn(s)\(typingSigns > 0 ? ", and their typing became slower with more corrections than usual" : "") — they look tired."
        case .dozingOff(let drowsinessLevel):
            return "The camera saw the user's eyes closed for more than \(drowsinessLevel == .deepSleep ? "a minute" : "15 seconds") while at the computer — they may be dozing off."
        case .lookingDownOften(let episodes, let phoneSeen):
            if phoneSeen {
                return "The camera saw a phone in the user's hands while their head was bowed without typing (\(episodes) time\(episodes == 1 ? "" : "s") in the last 15 minutes)."
            }
            return "The user bowed their head (most likely to a phone) without typing \(episodes) times in the last 15 minutes."
        case .lateNightStop(let sawTiredness):
            return "It is late at night, the user \(sawTiredness ? "looks tired" : "keeps losing focus"), and nothing else is planned on their calendar."
        case .distracted(let minutes, let ofLastMinutes, let keyword):
            return "About \(minutes) of the last \(ofLastMinutes) minutes went to a distraction window\(keyword.map { " (\($0))" } ?? ""), and the user is still on it."
        case .mealTime(let meal):
            return "It is well past the user's usual \(meal.name(replyInIndonesian: false)) time and they have not left the desk for a meal-length break."
        case .scattered(let switches, let places):
            return "In the last 10 minutes the user switched windows \(switches) times between \(places) different places, with no two that belong together — attention looks scattered."
        case .stuck:
            return "For several minutes the user has been looking for help (searches, Q&A or AI chats, error pages) and going back and forth, or correcting much more than usual — they may be stuck."
        case .awayFromScreen(let minutes):
            return "For \(minutes) minutes the user has been at the desk looking away from the screen (head down or turned) with no keyboard or mouse."
        }
    }

    static func pillQuestion(for careReason: TrollCareReason, replyInIndonesian: Bool) -> String {
        switch careReason {
        case .sittingTooLong(let minutes):
            return replyInIndonesian ? "Sudah \(minutes) menit duduk — istirahat 5 menit?" : "\(minutes) min at the desk — 5-minute break?"
        case .lookingTired, .dozingOff:
            return replyInIndonesian ? "Kelihatan capek — tidur sebentar? Saya bangunkan" : "You look tired — short nap? I'll wake you"
        case .lookingDownOften:
            return replyInIndonesian ? "Masih fokus?" : "Still focused?"
        case .lateNightStop:
            return replyInIndonesian ? "Sudah malam — lanjut besok?" : "It's late — continue tomorrow?"
        case .distracted:
            return replyInIndonesian ? "Balik kerja?" : "Back to work?"
        case .mealTime(let meal):
            return replyInIndonesian ? "Sudah \(meal.name(replyInIndonesian: true))?" : "Had \(meal.name(replyInIndonesian: false)) yet?"
        case .scattered:
            return replyInIndonesian ? "Banyak lompat jendela — fokus satu?" : "Many windows — pick one?"
        case .stuck:
            return replyInIndonesian ? "Lagi buntu? Mau saya bantu?" : "Stuck? Want my help?"
        case .awayFromScreen:
            return replyInIndonesian ? "Lagi pegang HP?" : "On your phone?"
        }
    }

    static func systemPrompt(replyInIndonesian: Bool) -> String {
        """
        You are Troll, a caring assistant that lives on the user's Mac. You noticed something about the user's wellbeing. \
        Write exactly what Troll says out loud: one or two short, warm, natural sentences in \(replyInIndonesian ? "Indonesian (address the user as Pak" : "English (address the user as sir")). \
        If it helps, mention what they are working on (for example a good stopping point) or a meeting that starts soon. \
        End with one yes/no question offering a short break (stand up, stretch, drink water, rest the eyes). \
        No lists, markdown, emojis, quotes or medical claims. Never mention the camera unless the reason is about tiredness.
        """
    }

    static func userMessage(
        careReason: TrollCareReason,
        recentWork: [TrollAppTimeTracker.TimeSpent],
        smoothedAttentionScore: Int?,
        nextEventDescription: String?,
        reactionSummary: String? = nil,
        now: Date
    ) -> String {
        var messageParts = [
            "Now: \(now.formatted(date: .omitted, time: .shortened)).",
            "What you noticed: \(reasonDescription(careReason))"
        ]
        let workLines = recentWorkLines(recentWork)
        if !workLines.isEmpty {
            messageParts.append("Windows the user had in front, last 45 minutes:\n" + workLines.joined(separator: "\n"))
        }
        if let smoothedAttentionScore {
            messageParts.append("Focus score (camera, keyboard, mouse and window, TrackerMode formula): \(smoothedAttentionScore)/100.")
        }
        if let nextEventDescription {
            messageParts.append("Next calendar event: \(nextEventDescription).")
        }
        if let reactionSummary {
            messageParts.append("How the user reacted to earlier break questions (adapt your tone; do not nag): \(reactionSummary)")
        }
        return messageParts.joined(separator: "\n")
    }

    /// "18 min — Code: TrollAgent.swift — troll" (+ "(distraction)").
    static func recentWorkLines(_ recentWork: [TrollAppTimeTracker.TimeSpent], limit: Int = 6) -> [String] {
        recentWork.prefix(limit).compactMap { timeSpent in
            let minutes = Int((timeSpent.seconds / 60).rounded())
            guard minutes >= 1 else { return nil }
            let titleText = timeSpent.windowTitle.isEmpty ? "" : ": " + String(timeSpent.windowTitle.prefix(90))
            let distractionText = timeSpent.distractionKeyword == nil ? "" : " (distraction)"
            return "- \(minutes) min — \(timeSpent.applicationName)\(titleText)\(distractionText)"
        }
    }

    /// Used when no cloud model is available (Local brain) or it fails.
    /// What Troll says for each check. Eye/phone/night checks use these
    /// directly (no model wait); sitting reminders use them as fallback.
    static func fallbackSpokenReminder(for careReason: TrollCareReason, replyInIndonesian: Bool, napMinutes: Int = 5) -> String {
        switch careReason {
        case .sittingTooLong(let minutes):
            return replyInIndonesian
                ? "Pak, sudah \(minutes) menit di depan laptop. Mau berdiri dan istirahat lima menit dulu?"
                : "Sir, you've been at it for \(minutes) minutes. Want to stand up and take a five-minute break?"
        case .lookingTired(let eyeClosures, let yawns, let typingSigns):
            // Nothing seen on the face: the sign was the typing alone.
            if eyeClosures == 0, yawns == 0, typingSigns > 0 {
                return replyInIndonesian
                    ? "Pak, ketikan Anda melambat dan lebih banyak koreksi dari biasanya. Capek ya? Mau tidur \(napMinutes) menit? Nanti saya bangunkan."
                    : "Sir, your typing has slowed down and you're correcting more than usual. Are you tired? Want to sleep for \(napMinutes) minutes? I'll wake you up."
            }
            let yawnTextEnglish = yawns > 0 ? " and you're yawning" : ""
            let yawnTextIndonesian = yawns > 0 ? " dan menguap" : ""
            return replyInIndonesian
                ? "Pak, mata Anda beberapa kali tertutup\(yawnTextIndonesian). Capek ya? Mau tidur \(napMinutes) menit? Nanti saya bangunkan."
                : "Sir, your eyes keep closing\(yawnTextEnglish). Are you tired? Want to sleep for \(napMinutes) minutes? I'll wake you up."
        case .dozingOff:
            return replyInIndonesian
                ? "Pak, sepertinya tadi sempat tertidur. Mau tidur \(napMinutes) menit dulu? Nanti saya bangunkan."
                : "Sir, I think you dozed off for a moment. Want to sleep for \(napMinutes) minutes? I'll wake you up."
        case .lookingDownOften(_, let phoneSeen):
            if phoneSeen {
                return replyInIndonesian
                    ? "Pak, saya lihat ada HP di tangan Anda. Masih fokus?"
                    : "Sir, I can see a phone in your hands. Are you still focused?"
            }
            return replyInIndonesian
                ? "Pak, saya lihat Anda beberapa kali menunduk ke HP. Masih fokus?"
                : "Sir, I've noticed you looking down at your phone a few times. Are you still focused?"
        case .lateNightStop(let sawTiredness):
            return replyInIndonesian
                ? "Pak, sudah malam\(sawTiredness ? " dan kelihatan capek" : " dan fokusnya mulai turun"), dan tidak ada acara lagi malam ini. Sebaiknya kita lanjutkan besok — istirahat lebih baik, jaga kesehatan. Mau saya catat sampai mana tadi?"
                : "Sir, it's late\(sawTiredness ? " and you look tired" : " and your focus is drifting"), and there's nothing else on your calendar tonight. Better to continue tomorrow — rest is better, take care of your health. Shall I save where you left off?"
        case .distracted(let minutes, let ofLastMinutes, let keyword):
            let whereEnglish = keyword.map { $0.capitalized } ?? "things other than work"
            let whereIndonesian = keyword.map { $0.capitalized } ?? "hal di luar kerja"
            return replyInIndonesian
                ? "Pak, sekitar \(minutes) dari \(ofLastMinutes) menit terakhir habis di \(whereIndonesian). Kita balik kerja?"
                : "Sir, about \(minutes) of the last \(ofLastMinutes) minutes went to \(whereEnglish). Shall we get back to work?"
        case .mealTime(let meal):
            return replyInIndonesian
                ? "Pak, sudah lewat jam \(meal.name(replyInIndonesian: true)) dan Anda belum beranjak. Sudah makan?"
                : "Sir, it's past your usual \(meal.name(replyInIndonesian: false)) time and you haven't left the desk. Have you eaten?"
        case .scattered(_, let places):
            return replyInIndonesian
                ? "Pak, sepuluh menit terakhir Anda lompat-lompat di \(places) jendela. Mau pilih satu hal dulu dan tutup yang lain?"
                : "Sir, you've jumped between \(places) windows in the last ten minutes. Want to pick one thing and close the rest?"
        case .stuck:
            return replyInIndonesian
                ? "Pak, sepertinya Anda bolak-balik mencari jalan keluar dari tadi. Mau saya lihat layarnya dan bantu?"
                : "Sir, you've been going back and forth for a while. Want me to take a look at your screen and help you find a way through?"
        case .awayFromScreen(let minutes):
            return replyInIndonesian
                ? "Pak, \(minutes) menit tidak melihat layar dan tangan diam. Lagi pegang HP?"
                : "Sir, \(minutes) minutes away from the screen with your hands still — are you on your phone?"
        }
    }

    /// The gentle sentences — said as they are, no question, no answer.
    static func nudgeSentence(for careNudge: TrollCareNudge, replyInIndonesian: Bool, settings: TrollWellbeingSettings = TrollWellbeingSettings()) -> String {
        let lookAwaySeconds = Int(settings.lookAwaySecondsThatRestTheEyes)
        switch careNudge {
        case .eyeRest:
            return replyInIndonesian
                ? "Pak, sudah \(settings.eyeRestMinutes) menit menatap layar. Coba lihat yang jauh selama \(lookAwaySeconds) detik, biar matanya istirahat."
                : "Sir, that's \(settings.eyeRestMinutes) minutes on the screen. Look at something far away for \(lookAwaySeconds) seconds — give your eyes a rest."
        case .tooCloseToScreen:
            return replyInIndonesian
                ? "Pak, wajah Anda terlalu dekat ke layar. Mundur sedikit ya, kira-kira sepanjang lengan."
                : "Sir, you're very close to the screen. Lean back a little — about an arm's length."
        case .dimLight:
            return replyInIndonesian
                ? "Pak, ruangannya cukup gelap. Nyalakan lampu supaya mata tidak cepat lelah."
                : "Sir, it's quite dark where you are. Turn on a light so your eyes don't tire so fast."
        case .coughing:
            return replyInIndonesian
                ? "Pak, dari tadi Anda cukup sering batuk. Mungkin minum air dulu."
                : "Sir, you've been coughing quite a bit. A glass of water might help."
        }
    }

    /// The same thing in a few words, shown in the pill under the notch
    /// while (or instead of) the sentence is spoken.
    static func pillNotice(for careNudge: TrollCareNudge, replyInIndonesian: Bool, settings: TrollWellbeingSettings = TrollWellbeingSettings()) -> String {
        let lookAwaySeconds = Int(settings.lookAwaySecondsThatRestTheEyes)
        switch careNudge {
        case .eyeRest:
            return replyInIndonesian ? "Istirahat mata — lihat jauh \(lookAwaySeconds) detik" : "Eye rest — look far away for \(lookAwaySeconds) s"
        case .tooCloseToScreen:
            return replyInIndonesian ? "Terlalu dekat — mundur sedikit" : "Too close — lean back a little"
        case .dimLight:
            return replyInIndonesian ? "Ruangan gelap — nyalakan lampu" : "Dim light — turn on a light"
        case .coughing:
            return replyInIndonesian ? "Sering batuk — minum air?" : "Coughing a lot — some water?"
        }
    }

    static func welcomeBackPillNotice(replyInIndonesian: Bool) -> String {
        replyInIndonesian ? "Selamat datang kembali" : "Welcome back"
    }

    /// Said after a "Try": makes clear nothing real was started.
    static func rehearsalClosingSentence(replyInIndonesian: Bool) -> String {
        replyInIndonesian
            ? "Itu tadi hanya latihan, Pak. Tidak ada yang dicatat atau dijalankan."
            : "That was only a rehearsal, sir. Nothing was recorded or started."
    }

    /// What Troll says after the answer, per kind of check.
    static func answerFollowUpSentence(for careReason: TrollCareReason, answeredYes: Bool, replyInIndonesian: Bool, napMinutes: Int = 5) -> String? {
        switch careReason {
        case .sittingTooLong:
            return nil // the break note sentence is said instead
        case .lookingTired, .dozingOff:
            if answeredYes {
                return replyInIndonesian
                    ? "Oke Pak, tidur saja. Saya bangunkan \(napMinutes) menit lagi."
                    : "Okay sir, close your eyes. I'll wake you up in \(napMinutes) minutes."
            }
            return replyInIndonesian ? "Baik Pak, saya tetap perhatikan ya." : "Alright sir, I'll keep an eye on you."
        case .lookingDownOften:
            if answeredYes {
                return replyInIndonesian
                    ? "Bagus, Pak. Lanjut — taruh HP agak jauh supaya lebih mudah fokus."
                    : "Great, sir. Keep going — putting the phone out of reach makes it easier."
            }
            return replyInIndonesian
                ? "Tidak apa-apa, Pak. Istirahat lima menit yang sungguhan lebih menyegarkan daripada HP. Saya simpan posisi kerja Anda."
                : "That's okay, sir. A real five-minute break refreshes more than the phone. I'll keep your place."
        case .lateNightStop:
            if answeredYes { return nil } // the good-night note sentence is said instead
            return replyInIndonesian ? "Baik Pak, tapi jangan terlalu larut ya." : "Okay sir, just don't stay up too late."
        case .distracted:
            if answeredYes {
                return replyInIndonesian ? "Bagus, Pak. Ayo lanjut." : "Good, sir. Back to it."
            }
            return replyInIndonesian
                ? "Baik Pak, silakan santai dulu. Saya tidak tanya lagi soal ini selama satu jam."
                : "Alright sir, enjoy it. I won't ask about this again for an hour."
        case .mealTime:
            if answeredYes {
                return replyInIndonesian ? "Bagus, Pak." : "Good, sir."
            }
            return replyInIndonesian
                ? "Makan dulu, Pak. Saya simpan posisi kerja Anda."
                : "Go and eat, sir. I'll keep your place."
        case .scattered:
            if answeredYes {
                return replyInIndonesian ? "Bagus, Pak. Satu hal dulu." : "Good, sir. One thing at a time."
            }
            return replyInIndonesian ? "Baik Pak, saya tidak tanya ini lagi selama satu jam." : "Alright sir, I won't ask about this for an hour."
        case .stuck:
            // Yes: the help itself follows (Troll looks at the screen).
            if answeredYes { return nil }
            return replyInIndonesian ? "Baik Pak, saya tidak ganggu." : "Okay sir, I'll stay out of your way."
        case .awayFromScreen:
            if answeredYes {
                return replyInIndonesian ? "Oke Pak. Kalau sudah, saya simpan posisi kerja Anda." : "Okay sir. When you're done, your place is kept."
            }
            return replyInIndonesian
                ? "Baik Pak, kerja di luar layar. Saya tidak tanya itu lagi selama satu jam."
                : "Got it, sir — working off the screen. I won't ask about that for an hour."
        }
    }

    static func goodNightSentence(leftOffNote: String?, replyInIndonesian: Bool) -> String {
        let noteText = leftOffNote.map { replyInIndonesian ? " Saya catat: \($0)" : " I saved it: \($0)" } ?? ""
        return replyInIndonesian
            ? "Selamat malam, Pak.\(noteText) Besok kita lanjutkan."
            : "Good night, sir.\(noteText) We'll pick it up tomorrow."
    }

    static func wakeUpSentence(napMinutes: Int, isSecondTry: Bool, replyInIndonesian: Bool) -> String {
        if isSecondTry {
            return replyInIndonesian ? "Pak, bangun ya. Waktunya lanjut." : "Sir, time to wake up please."
        }
        return replyInIndonesian
            ? "Pak, sudah \(napMinutes) menit. Waktunya bangun — bagaimana rasanya sekarang?"
            : "Sir, \(napMinutes) minutes are up. Time to wake up — how do you feel?"
    }

    static func leftOffSystemPrompt(replyInIndonesian: Bool) -> String {
        """
        The user is taking a break. From the windows they had in front of them, write ONE short sentence (max 20 words) in \
        \(replyInIndonesian ? "Indonesian" : "English") saying what they were working on, so they can pick it up after the break. \
        Name the file, page or document if the titles show it. Ignore distractions. No markdown, no quotes.
        """
    }

    /// Without a model: the window they spent the most time in.
    static func fallbackLeftOffNote(recentWork: [TrollAppTimeTracker.TimeSpent], replyInIndonesian: Bool) -> String? {
        guard let mainWork = recentWork.first(where: { $0.distractionKeyword == nil }) ?? recentWork.first else { return nil }
        let placeText = mainWork.windowTitle.isEmpty ? mainWork.applicationName : "\(mainWork.applicationName) — \(mainWork.windowTitle.prefix(80))"
        return replyInIndonesian ? "Tadi sedang di \(placeText)." : "You were in \(placeText)."
    }

    static func breakAcceptedSentence(leftOffNote: String?, replyInIndonesian: Bool) -> String {
        guard let leftOffNote else {
            return replyInIndonesian ? "Oke Pak, selamat istirahat." : "Okay sir, enjoy the break."
        }
        return replyInIndonesian
            ? "Oke Pak, saya catat: \(leftOffNote) Selamat istirahat."
            : "Okay sir, I noted it: \(leftOffNote) Enjoy the break."
    }

    /// "You were away 3 minutes" — plus the left-off note when there is one.
    static func welcomeBackAfterSteppingAwaySentence(awaySeconds: Int, leftOffNote: String?, replyInIndonesian: Bool) -> String {
        let awayMinutes = max(1, Int((Double(awaySeconds) / 60).rounded()))
        let awayText: String
        if awaySeconds < 45 {
            awayText = replyInIndonesian ? "sekitar setengah menit" : "about half a minute"
        } else if replyInIndonesian {
            awayText = awayMinutes == 1 ? "sekitar satu menit" : "\(awayMinutes) menit"
        } else {
            awayText = awayMinutes == 1 ? "about a minute" : "\(awayMinutes) minutes"
        }
        let noteText = leftOffNote.map { replyInIndonesian ? " Tadi: \($0)" : " Before you left: \($0)" } ?? ""
        return replyInIndonesian
            ? "Selamat datang kembali, Pak. Tadi pergi \(awayText).\(noteText)"
            : "Welcome back, sir. You were away \(awayText).\(noteText)"
    }

    static func welcomeBackSentence(leftOffNote: String, awayMinutes: Int, replyInIndonesian: Bool) -> String {
        replyInIndonesian
            ? "Selamat datang kembali, Pak. Sebelum istirahat: \(leftOffNote)"
            : "Welcome back, sir. Before the break: \(leftOffNote)"
    }

    /// The model's text made safe to speak: no quotes/markdown, one paragraph,
    /// not too long. nil when nothing usable is left.
    static func cleanedSpokenText(_ modelText: String) -> String? {
        var cleanedText = modelText
            .replacingOccurrences(of: #"[*_#`"“”]"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedText.isEmpty else { return nil }
        if cleanedText.count > maximumSpokenCharacters {
            let shortenedText = String(cleanedText.prefix(maximumSpokenCharacters))
            if let lastSentenceEnd = shortenedText.lastIndex(where: { ".?!".contains($0) }) {
                cleanedText = String(shortenedText[...lastSentenceEnd])
            } else {
                cleanedText = shortenedText
            }
        }
        return cleanedText
    }
}

// MARK: - Keyboard, mouse and window (TrackerMode main.js + session.js)

nonisolated enum TrollActivityScores {
    /// TrackerMode tracker.js: the mouse is "active" for 30 s after it moved,
    /// the keyboard for 60 s after a key.
    static let mouseIdleSecondsBeforeInactive: TimeInterval = 30
    static let keyboardIdleSecondsBeforeInactive: TimeInterval = 60

    /// main.js: 100 while active, then 100 − 2 × idle seconds.
    static func mouseScore(secondsSinceMouseInput: TimeInterval) -> Int {
        secondsSinceMouseInput < mouseIdleSecondsBeforeInactive ? 100 : max(0, 100 - Int(secondsSinceMouseInput * 2))
    }

    static func keyboardScore(secondsSinceKeyboardInput: TimeInterval) -> Int {
        secondsSinceKeyboardInput < keyboardIdleSecondsBeforeInactive ? 100 : max(0, 100 - Int(secondsSinceKeyboardInput * 2))
    }

    /// main.js: a distraction app in front scores 0.
    static func windowScore(distractionKeyword: String?) -> Int {
        distractionKeyword == nil ? 100 : 0
    }

    /// session.js `updateFocusScore`: camera 40 %, mouse/keyboard/window 20 %
    /// each; without the camera 33 / 33 / 34 %.
    static func combinedFocusScore(cameraScore: Int?, mouseScore: Int, keyboardScore: Int, windowScore: Int) -> Int {
        let weightedScore: Double
        if let cameraScore {
            weightedScore = Double(cameraScore) * 0.40 + Double(mouseScore) * 0.20 + Double(keyboardScore) * 0.20 + Double(windowScore) * 0.20
        } else {
            weightedScore = Double(mouseScore) * 0.33 + Double(keyboardScore) * 0.33 + Double(windowScore) * 0.34
        }
        return max(0, min(100, Int(weightedScore.rounded())))
    }
}

// MARK: - Learning from the user's answers (Hermes-style self-improvement)

/// One break question and the user's answer, kept on disk so Troll can learn.
nonisolated struct TrollCareHistoryEntry: Codable, Equatable, Sendable {
    let date: Date
    /// "sitting", "tired" or "dozing".
    let reasonKind: String
    let sittingMinutes: Int
    let reminderLimitMinutes: Int
    let acceptedBreak: Bool

    static func reasonKind(for careReason: TrollCareReason) -> String {
        switch careReason {
        case .sittingTooLong: return "sitting"
        case .lookingTired: return "tired"
        case .dozingOff: return "dozing"
        case .lookingDownOften: return "phone"
        case .lateNightStop: return "late"
        case .distracted: return "distracted"
        case .mealTime: return "meal"
        case .scattered: return "scattered"
        case .stuck: return "stuck"
        case .awayFromScreen: return "awayFromScreen"
        }
    }
}

nonisolated enum TrollCareLearning {
    static let lookBackDays = 7
    static let maximumHistoryEntries = 300
    static let minimumFirstRemindersToLearn = 3
    static let minimumAcceptedBreaksToLearn = 2
    /// Below this share of "yes" at the first reminder, the timing is wrong.
    static let lowFirstReminderAcceptance = 0.34
    /// Troll never learns to wait longer than this before suggesting a break.
    static let maximumLearnedLimitMinutes = 50

    /// When the user keeps saying "later" to the first reminder but does take
    /// the break a little later, remind at the time they actually stop
    /// (median of accepted breaks, rounded to 5 min, never above 50).
    /// nil = keep the current limit.
    static func learnedSittingLimit(history: [TrollCareHistoryEntry], currentLimitMinutes: Int, now: Date) -> Int? {
        let recentSittingEntries = history.filter {
            $0.reasonKind == "sitting" && now.timeIntervalSince($0.date) <= Double(lookBackDays) * 24 * 60 * 60
        }
        let firstReminders = recentSittingEntries.filter { $0.sittingMinutes <= $0.reminderLimitMinutes + 2 }
        guard firstReminders.count >= minimumFirstRemindersToLearn else { return nil }
        let firstReminderAcceptance = Double(firstReminders.filter(\.acceptedBreak).count) / Double(firstReminders.count)
        guard firstReminderAcceptance < lowFirstReminderAcceptance else { return nil }
        let acceptedSittingMinutes = recentSittingEntries.filter(\.acceptedBreak).map(\.sittingMinutes).sorted()
        guard acceptedSittingMinutes.count >= minimumAcceptedBreaksToLearn else { return nil }
        let medianAcceptedMinutes = acceptedSittingMinutes[acceptedSittingMinutes.count / 2]
        let roundedMinutes = Int((Double(medianAcceptedMinutes) / 5).rounded()) * 5
        let learnedLimitMinutes = min(maximumLearnedLimitMinutes, roundedMinutes)
        return learnedLimitMinutes > currentLimitMinutes ? learnedLimitMinutes : nil
    }

    /// For the care-writer prompt, so the wording fits how this user reacts.
    static func reactionSummary(history: [TrollCareHistoryEntry], now: Date) -> String? {
        let recentEntries = history.filter { now.timeIntervalSince($0.date) <= Double(lookBackDays) * 24 * 60 * 60 }
        guard !recentEntries.isEmpty else { return nil }
        let todaysEntries = recentEntries.filter { Calendar.current.isDate($0.date, inSameDayAs: now) }
        var summaryParts = ["Last \(lookBackDays) days: \(recentEntries.count) break questions, \(recentEntries.filter(\.acceptedBreak).count) answered yes."]
        let acceptedSittingMinutes = recentEntries.filter { $0.acceptedBreak && $0.reasonKind == "sitting" }.map(\.sittingMinutes).sorted()
        if !acceptedSittingMinutes.isEmpty {
            summaryParts.append("They usually agree to a break after about \(acceptedSittingMinutes[acceptedSittingMinutes.count / 2]) minutes at the desk.")
        }
        if !todaysEntries.isEmpty {
            summaryParts.append("Today: \(todaysEntries.filter(\.acceptedBreak).count) yes, \(todaysEntries.filter { !$0.acceptedBreak }.count) later/no.")
        }
        return summaryParts.joined(separator: " ")
    }
}


// MARK: - Late at night

nonisolated enum TrollCarePolicy {
    /// From 22:00 until 05:00 Troll suggests stopping instead of a nap.
    static let lateNightStartHour = 22
    static let lateNightEndHour = 5
    /// "Nothing else planned" = no calendar event in the next 3 hours.
    static let upcomingEventLookAheadHours = 3
    static let minutesBetweenLateNightSuggestions = 30

    static func isLateNight(_ date: Date, calendar: Calendar = .current, startMinute: Int = lateNightStartHour * 60) -> Bool {
        let timeComponents = calendar.dateComponents([.hour, .minute], from: date)
        let minuteOfDay = (timeComponents.hour ?? 0) * 60 + (timeComponents.minute ?? 0)
        return minuteOfDay >= startMinute || minuteOfDay < lateNightEndHour * 60
    }

    /// Late at night with nothing planned, a tired or distracted moment
    /// becomes "let's continue tomorrow" — at most every 30 minutes.
    static func reasonConsideringTheTime(
        _ careReason: TrollCareReason,
        now: Date,
        upcomingEventCount: Int,
        lastLateNightSuggestionDate: Date?,
        calendar: Calendar = .current,
        lateNightStartMinute: Int = lateNightStartHour * 60
    ) -> TrollCareReason {
        guard isLateNight(now, calendar: calendar, startMinute: lateNightStartMinute), upcomingEventCount == 0 else { return careReason }
        if let lastLateNightSuggestionDate,
           now.timeIntervalSince(lastLateNightSuggestionDate) < Double(minutesBetweenLateNightSuggestions) * 60 {
            return careReason
        }
        switch careReason {
        case .lookingTired, .dozingOff:
            return .lateNightStop(sawTiredness: true)
        case .lookingDownOften, .distracted, .scattered, .awayFromScreen:
            return .lateNightStop(sawTiredness: false)
        case .sittingTooLong, .lateNightStop, .mealTime, .stuck:
            return careReason
        }
    }
}

// MARK: - Dataset for a personal model later (numbers only)

/// The user's answer to a care check. "No answer" (the 45 s timeout) is kept
/// apart from "no": for training it means "unknown", not "not tired".
nonisolated enum TrollCareAnswer: String, Codable, Sendable {
    case yes
    case no
    case noAnswer
}

/// What the sensors said at one moment — numbers only, no picture, no
/// window titles or app names, so the dataset can be shared for research.
nonisolated struct TrollCareFeatures: Codable, Equatable, Sendable {
    var hourOfDay: Int
    var weekday: Int
    var isLateNight: Bool
    var sittingMinutes: Int
    var isOnBreak: Bool
    var isNapping: Bool
    var isCameraOn: Bool
    var isFaceVisible: Bool?
    var eyesClosedShareLastMinute: Double?
    var blinksPerMinute: Double?
    var eyeClosuresLastTenMinutes: Int
    var yawnsLastTenMinutes: Int
    var headDownEpisodesLastFifteenMinutes: Int
    var headDownSecondsNow: Double?
    var mouthOpenness: Double?
    var cameraAttentionScore: Int?
    var focusScore: Int
    var keyboardScore: Int
    var mouseScore: Int
    var windowScore: Int
    var secondsSinceKeyboard: Double
    var secondsSinceMouse: Double
    var distractionMinutesLastFortyFiveMinutes: Double
    var upcomingEventCount: Int?
    /// Eyebrow-to-eye distance ÷ eye width (TrollBrowMeasure). Recorded only:
    /// lowered brows may show confusion — to be checked on this user's data.
    var browEyeGap: Double? = nil
    var isInDeepFocus: Bool? = nil
    /// Behaviour patterns (schema 4): windows of the last 10 minutes, stuck,
    /// and the room (sound types only; nil = not listened to).
    var switchesPerMinute: Double? = nil
    var scatteredDegree: Double? = nil
    var stuckDegree: Double? = nil
    var messagingChecks: Int? = nil
    var helpVisits: Int? = nil
    var secondsTalkingLastMinute: Double? = nil
    var isConversationInTheRoom: Bool? = nil
    var coughsLastHalfHour: Int? = nil
    /// Body and phone (schema 5, camera body pose; nil = camera off or no body seen).
    var areArmsRaised: Bool? = nil
    var isStanding: Bool? = nil
    var areHandsTogetherInFrontOfChest: Bool? = nil
    /// The built-in classifier's "phone" confidence, newest of the last 30 s.
    var phoneConfidence: Double? = nil
    /// Zoned out (recorded only): the gaze ratio's spread over 20 s and how
    /// long the current stare has lasted (0 = not staring).
    var gazeSpread: Double? = nil
    var zonedOutSeconds: Double? = nil
}

/// One line of memory/care-dataset.jsonl.
nonisolated struct TrollCareDatasetRow: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 5

    var schemaVersion = TrollCareDatasetRow.currentSchemaVersion
    let date: Date
    /// "check" (a question + the answer = a label), "sign" (eyes closed,
    /// yawn, head down) or "periodic" (every 5 minutes at the desk).
    let rowKind: String
    var reasonKind: String?
    var signKind: String?
    /// For signs with a length: how many seconds it lasted (e.g. the whole
    /// eye closure, written when the eyes open again). Added in schema 2.
    var signSeconds: Double? = nil
    var answer: TrollCareAnswer?
    let features: TrollCareFeatures
}

nonisolated enum TrollCareDataset {
    static let fileName = "care-dataset.jsonl"
    static let secondsBetweenPeriodicRows: TimeInterval = 5 * 60

    /// One JSON object per line (pandas: `read_json(path, lines=True)`).
    static func jsonLine(for datasetRow: TrollCareDatasetRow) -> String? {
        let rowEncoder = JSONEncoder()
        rowEncoder.dateEncodingStrategy = .iso8601
        rowEncoder.outputFormatting = [.sortedKeys]
        guard let rowData = try? rowEncoder.encode(datasetRow) else { return nil }
        return String(decoding: rowData, as: UTF8.self)
    }

    static func row(fromJSONLine jsonLine: String) -> TrollCareDatasetRow? {
        let rowDecoder = JSONDecoder()
        rowDecoder.dateDecodingStrategy = .iso8601
        return try? rowDecoder.decode(TrollCareDatasetRow.self, from: Data(jsonLine.utf8))
    }

    static func shouldWritePeriodicRow(lastPeriodicRowDate: Date?, now: Date, isUserAtTheDesk: Bool) -> Bool {
        guard isUserAtTheDesk else { return false }
        guard let lastPeriodicRowDate else { return true }
        return now.timeIntervalSince(lastPeriodicRowDate) >= secondsBetweenPeriodicRows
    }

    /// Three decimals keep the file small without losing anything useful.
    static func rounded(_ value: Double?) -> Double? {
        value.map { ($0 * 1000).rounded() / 1000 }
    }
}


// MARK: - HUD: where to draw, posture, distance, light

/// Maps a point of the camera image onto the view that shows the camera
/// "aspect fill" (the picture covers the view; the overflow is cropped).
nonisolated enum TrollCameraOverlayGeometry {
    /// `normalizedImagePoint`: 0…1 from the left/top of the image.
    static func viewPoint(
        forNormalizedImagePoint normalizedImagePoint: CGPoint,
        imageAspectRatio: Double,
        viewSize: CGSize,
        isMirrored: Bool
    ) -> CGPoint {
        guard viewSize.width > 0, viewSize.height > 0, imageAspectRatio > 0 else { return .zero }
        let viewAspectRatio = Double(viewSize.width / viewSize.height)
        var shownWidth = viewSize.width
        var shownHeight = viewSize.height
        if viewAspectRatio > imageAspectRatio {
            shownHeight = viewSize.width / CGFloat(imageAspectRatio)
        } else {
            shownWidth = viewSize.height * CGFloat(imageAspectRatio)
        }
        let horizontalShare = isMirrored ? 1 - normalizedImagePoint.x : normalizedImagePoint.x
        return CGPoint(
            x: (viewSize.width - shownWidth) / 2 + horizontalShare * shownWidth,
            y: (viewSize.height - shownHeight) / 2 + normalizedImagePoint.y * shownHeight
        )
    }

    static func viewRect(
        forNormalizedImageRect normalizedImageRect: CGRect,
        imageAspectRatio: Double,
        viewSize: CGSize,
        isMirrored: Bool
    ) -> CGRect {
        let firstCorner = viewPoint(forNormalizedImagePoint: CGPoint(x: normalizedImageRect.minX, y: normalizedImageRect.minY), imageAspectRatio: imageAspectRatio, viewSize: viewSize, isMirrored: isMirrored)
        let oppositeCorner = viewPoint(forNormalizedImagePoint: CGPoint(x: normalizedImageRect.maxX, y: normalizedImageRect.maxY), imageAspectRatio: imageAspectRatio, viewSize: viewSize, isMirrored: isMirrored)
        return CGRect(
            x: min(firstCorner.x, oppositeCorner.x),
            y: min(firstCorner.y, oppositeCorner.y),
            width: abs(oppositeCorner.x - firstCorner.x),
            height: abs(oppositeCorner.y - firstCorner.y)
        )
    }
}

nonisolated enum TrollCareLevel: String, Sendable {
    case good, warning, critical, unknown
}

/// Posture, distance and light for the HUD — all from the camera's numbers.
/// Distance is an ESTIMATE from the size of the face in the picture
/// (assumes an average face and a typical laptop camera): ± about 25 %.
nonisolated struct TrollWellbeingAssessment: Equatable, Sendable {
    let postureText: String
    let postureLevel: TrollCareLevel
    let distanceText: String
    let distanceLevel: TrollCareLevel
    let lightText: String
    let lightLevel: TrollCareLevel
    let estimatedDistanceCentimeters: Int?
    /// For the "too close" and "dim light" scenarios.
    var isTooClose = false
    var isLightLow = false

    /// Vision's face box (forehead to chin) of an average adult.
    static let assumedFaceBoxHeightCentimeters = 18.0
    /// Typical laptop webcam: ≈65° wide at 16:9 → ≈40° tall.
    static let assumedVerticalFieldOfViewDegrees = 40.0
    /// Eye-care guidance: about an arm's length from the screen.
    static let tooCloseCentimeters = 40.0
    static let farCentimeters = 90.0
    static let tiltedRollInRadians = 0.21
    static let lowLightBrightness = 0.22
    static let veryBrightBrightness = 0.80

    static let unknown = TrollWellbeingAssessment(
        postureText: "—", postureLevel: .unknown,
        distanceText: "—", distanceLevel: .unknown,
        lightText: "—", lightLevel: .unknown,
        estimatedDistanceCentimeters: nil
    )

    /// `faceBoxHeightFraction`: face box height ÷ image height. The height is
    /// used because 4:3 and 16:9 camera modes share the same vertical view.
    static func estimatedDistanceCentimeters(faceBoxHeightFraction: Double) -> Double? {
        guard faceBoxHeightFraction > 0.02 else { return nil }
        let halfViewTangent = tan(assumedVerticalFieldOfViewDegrees / 2 * .pi / 180)
        return assumedFaceBoxHeightCentimeters / (2 * halfViewTangent * faceBoxHeightFraction)
    }

    static func assess(
        isFaceVisible: Bool,
        faceBoxHeightFraction: Double?,
        headPose: TrollHeadPose,
        headRollInRadians: Double?,
        frameBrightness: Double?
    ) -> TrollWellbeingAssessment {
        var lightText = "—"
        var lightLevel = TrollCareLevel.unknown
        var isLightLow = false
        if let frameBrightness {
            if frameBrightness < lowLightBrightness {
                lightText = "Low"
                lightLevel = .warning
                isLightLow = true
            } else if frameBrightness > veryBrightBrightness {
                lightText = "Very bright"
                lightLevel = .warning
            } else {
                lightText = "Good"
                lightLevel = .good
            }
        }
        guard isFaceVisible else {
            return TrollWellbeingAssessment(
                postureText: "—", postureLevel: .unknown,
                distanceText: "—", distanceLevel: .unknown,
                lightText: lightText, lightLevel: lightLevel,
                estimatedDistanceCentimeters: nil,
                isLightLow: isLightLow
            )
        }

        var distanceText = "—"
        var distanceLevel = TrollCareLevel.unknown
        var estimatedCentimeters: Int?
        var isTooClose = false
        if let faceBoxHeightFraction, let distanceCentimeters = estimatedDistanceCentimeters(faceBoxHeightFraction: faceBoxHeightFraction) {
            let roundedCentimeters = Int((distanceCentimeters / 5).rounded()) * 5
            estimatedCentimeters = roundedCentimeters
            if distanceCentimeters < tooCloseCentimeters {
                distanceText = "Too close · ≈\(roundedCentimeters) cm"
                distanceLevel = .critical
                isTooClose = true
            } else if distanceCentimeters > farCentimeters {
                distanceText = "Far · ≈\(roundedCentimeters) cm"
                distanceLevel = .warning
            } else {
                distanceText = "Optimal · ≈\(roundedCentimeters) cm"
                distanceLevel = .good
            }
        }

        let postureText: String
        let postureLevel: TrollCareLevel
        if isTooClose {
            postureText = "Leaning in"
            postureLevel = .warning
        } else if headPose == .lookingDown {
            postureText = "Head down"
            postureLevel = .warning
        } else if let headRollInRadians, abs(headRollInRadians) > tiltedRollInRadians {
            postureText = "Head tilted"
            postureLevel = .warning
        } else if headPose == .turnedAside {
            postureText = "Turned away"
            postureLevel = .warning
        } else if headPose == .unknown {
            postureText = "—"
            postureLevel = .unknown
        } else {
            postureText = "Good"
            postureLevel = .good
        }
        return TrollWellbeingAssessment(
            postureText: postureText, postureLevel: postureLevel,
            distanceText: distanceText, distanceLevel: distanceLevel,
            lightText: lightText, lightLevel: lightLevel,
            estimatedDistanceCentimeters: estimatedCentimeters,
            isTooClose: isTooClose,
            isLightLow: isLightLow
        )
    }
}

/// "Focus ↑ +12 %": the last 5 minutes against the 5 minutes before.
nonisolated enum TrollFocusTrend {
    static let windowSeconds: TimeInterval = 5 * 60
    static let minimumPointsPerWindow = 6

    /// nil until both windows have enough points.
    static func percentChange(scoresWithDates: [(date: Date, score: Int)], now: Date) -> Int? {
        let recentScores = scoresWithDates.filter { now.timeIntervalSince($0.date) <= windowSeconds }.map(\.score)
        let earlierScores = scoresWithDates.filter {
            let age = now.timeIntervalSince($0.date)
            return age > windowSeconds && age <= 2 * windowSeconds
        }.map(\.score)
        guard recentScores.count >= minimumPointsPerWindow, earlierScores.count >= minimumPointsPerWindow else { return nil }
        let recentMean = Double(recentScores.reduce(0, +)) / Double(recentScores.count)
        let earlierMean = Double(earlierScores.reduce(0, +)) / Double(earlierScores.count)
        guard earlierMean > 0 else { return nil }
        return Int(((recentMean - earlierMean) / earlierMean * 100).rounded())
    }
}

// MARK: - The care log (tagged, for people and for AI)

/// What kind of thing a care-log line is. The raw value is the tag written
/// in the log — "[care:eye_closure_ended]" — and never changes, so a person,
/// a script or an AI can rely on it.
nonisolated enum TrollCareLogTag: String, CaseIterable, Sendable {
    case started = "started"
    case settingChanged = "setting_changed"
    case cameraOn = "camera_on"
    case cameraOff = "camera_off"
    case eyesClosed = "eyes_closed"
    case eyesStillClosed = "eyes_still_closed"
    case eyeClosureEnded = "eye_closure_ended"
    case yawn = "yawn"
    case headDown = "head_down"
    case steppedAway = "stepped_away"
    case cameBack = "came_back"
    case breakStarted = "break_started"
    case breakEnded = "break_ended"
    case asked = "asked"
    case answered = "answered"
    case said = "said"
    case postponed = "postponed"
    case napStarted = "nap_started"
    case napOver = "nap_over"
    case noted = "noted"
    case learned = "learned"
    case rehearsal = "rehearsal"
    case noticeShown = "notice_shown"
    case heeded = "heeded"
    case typingFatigue = "typing_fatigue"
    case held = "held"
    case wentQuiet = "went_quiet"
    case state = "state"
    case eyesRelearned = "eyes_relearned"
    case corrected = "corrected"
    case heard = "heard"
    case stretched = "stretched"
    case stoodUp = "stood_up"
    case satDown = "sat_down"
    case walking = "walking"
    case phoneSeen = "phone_seen"
    case zonedOut = "zoned_out"

    /// One line of the legend.
    var meaning: String {
        switch self {
        case .started: return "Troll Care started"
        case .settingChanged: return "the user changed a Troll Care setting or switched a scenario on/off"
        case .cameraOn: return "the camera started watching"
        case .cameraOff: return "the camera stopped"
        case .eyesClosed: return "one eye closure reached a level (level=drowsy over 3 s, microsleep over 15 s, deep sleep over 60 s)"
        case .eyesStillClosed: return "the eyes are still closed (seconds so far)"
        case .eyeClosureEnded: return "an eye closure of at least 1 s ended (seconds = its whole length)"
        case .yawn: return "a yawn (mouth wide open for 2 s)"
        case .headDown: return "head bowed without typing — most likely the phone (count = episodes in 15 min)"
        case .steppedAway: return "the face left the camera and nothing was typed for 10 s"
        case .cameBack: return "the user is back (seconds = how long they were away)"
        case .breakStarted: return "a real break began (away long enough)"
        case .breakEnded: return "the break is over (minutes away)"
        case .asked: return "Troll asked a yes/no question (scenario = which one)"
        case .answered: return "the user's answer to that question (answer = yes, no or none)"
        case .said: return "Troll said one sentence without a question (scenario = which one)"
        case .postponed: return "a question was put off (meeting, or Troll became busy)"
        case .napStarted: return "the user accepted a nap (minutes)"
        case .napOver: return "the nap ended and Troll woke the user"
        case .noted: return "Troll saved where the user left off"
        case .learned: return "Troll changed the break time from the user's answers"
        case .rehearsal: return "the user pressed Try — not a real event"
        case .noticeShown: return "a gentle reminder was shown silently in the pill (scenario = which one)"
        case .heeded: return "the user did what the silent notice asked, so nothing was said"
        case .typingFatigue: return "typing became slower with more corrections than this user's habit (a tired sign)"
        case .held: return "a question or reminder is waiting for a breakpoint because the user is in deep focus or typing"
        case .wentQuiet: return "three \"later\"s in a row: Troll said it stops asking about breaks until a real one"
        case .state: return "what Troll understands the user to be doing changed (from, to: working, deepFocus, tired, distracted, away, onBreak, napping, idle)"
        case .eyesRelearned: return "the eye levels are learned again: eyes read as closed half the time while the hands were busy, which cannot be true"
        case .corrected: return "the user told Troll it was wrong, or what they are doing (correction, activity) — Troll believes and learns from it"
        case .heard: return "what the microphone hears in the room changed (sound types only, never words): talking, singing, eating, coughing…"
        case .stretched: return "arms raised above the shoulders for 3 s or more — a stretch (camera body pose; seconds)"
        case .stoodUp: return "the camera saw the user stand up (the torso in view, or the shoulders far above where they are while typing)"
        case .satDown: return "the user sat down again (seconds = how long they stood)"
        case .walking: return "standing and moving across the camera picture"
        case .phoneSeen: return "Apple's built-in image classifier saw a phone (confidence 0–1); it is asked only when the head is down or both hands are together in front of the chest"
        case .zonedOut: return "staring for a minute or more — eyes open toward the screen, gaze and head still, hands still, the same window, no video (seconds). Recorded only: uncertain, never acted on"
        }
    }
}

nonisolated enum TrollCareLogFormat {
    /// One line per event, the same in troll.log and in the care-log file:
    /// "2026-11-16T02:24:12+08:00 [care:eye_closure_ended] Eyes were closed 4.9 s in total | seconds=4.9 focus=95"
    /// — time, tag, a sentence for people, then key=value numbers.
    static func line(date: Date, tag: TrollCareLogTag, text: String, values: [(key: String, value: String)], timeZone: TimeZone = .current) -> String {
        let timestampFormatter = ISO8601DateFormatter()
        timestampFormatter.formatOptions = [.withInternetDateTime]
        timestampFormatter.timeZone = timeZone
        // One event = one line, whatever the sentence contains.
        let oneLineText = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "|", with: "/")
        var logLine = "\(timestampFormatter.string(from: date)) [care:\(tag.rawValue)] \(oneLineText)"
        if !values.isEmpty {
            logLine += " | " + values.map { "\($0.key)=\($0.value.replacingOccurrences(of: " ", with: "_"))" }.joined(separator: " ")
        }
        return logLine
    }

    /// One file per day in Troll's memory folder.
    static func fileName(for date: Date, calendar: Calendar = .current) -> String {
        "care-log-\(TrollCareScenarioTally.dayKey(for: date, calendar: calendar)).txt"
    }
}

/// How Troll Care measures and decides, as text an AI can read — written from
/// the same constants the rules use, so it cannot drift away from them.
nonisolated enum TrollCareGlossary {
    static func text(settings: TrollWellbeingSettings, napMinutes: Int) -> String {
        func percent(_ share: Double) -> String { "\(Int((share * 100).rounded())) %" }
        func number(_ value: Double) -> String { String(format: "%g", value) }
        let analyzer = TrollAttentionAnalyzer.self
        let assessment = TrollWellbeingAssessment.self
        let halfViewDegrees = assessment.assumedVerticalFieldOfViewDegrees / 2

        var glossaryLines = [
            "HOW TROLL CARE MEASURES (Troll's own sensors on this Mac; the camera picture is turned into numbers and never kept)",
            "",
            "Camera — 8 analysed frames a second (Apple Vision, largest face):",
            "- eye openness = eye height ÷ eye width, mean of both eyes. Eyes count as CLOSED below \(percent(analyzer.closedShareOfOpenEyeLevel)) of this user's own open-eye level (the 80th percentile of their open-eye readings of about 5 minutes). Not judged while the head is bowed or turned.",
            "- eye closure levels: over \(number(analyzer.drowsyAfterEyesClosedSeconds)) s = drowsy, over \(number(analyzer.microsleepAfterEyesClosedSeconds)) s = microsleep, over \(number(analyzer.deepSleepAfterEyesClosedSeconds)) s = deep sleep.",
            "- blinks per minute = closures that began in the last 60 s. eyes_closed_share = share of the last minute with closed eyes (PERCLOS-style).",
            "- yawn = mouth openness (inner-lip height ÷ mouth width) at least \(number(analyzer.yawnMouthOpenness)) for \(number(analyzer.yawnSeconds)) s.",
            "- head: turned aside when |yaw| is over \(number(analyzer.turnedAsideYawInRadians)) rad; looking down / up when the pitch differs from the user's usual pitch by more than \(number(analyzer.tiltedPitchInRadians)) rad.",
            "- distance ≈ \(number(assessment.assumedFaceBoxHeightCentimeters)) cm ÷ (2 × tan(\(number(halfViewDegrees))°) × face height ÷ picture height). An ESTIMATE (about ±25 %, not calibrated): under \(number(assessment.tooCloseCentimeters)) cm = too close, over \(number(assessment.farCentimeters)) cm = far.",
            "- posture is HEAD posture only (leaning in, head down, tilted over \(number(assessment.tiltedRollInRadians)) rad, turned away) — the camera cannot see the back.",
            "- light = mean brightness of the picture, 0 black … 1 white; under \(number(assessment.lowLightBrightness)) = low.",
            "",
            "Scores, 0–100:",
            "- camera (attention) score = 40 + eyes open 15 (closed −15) + gaze centre 20 (to a side 5) + head forward 20 (turned aside 5, looking down −10) + face centred 10 + 10–25 blinks/min 5 (over 35/min −5); mean of the last \(analyzer.scoreHistoryLength) frames.",
            "- mouse score = 100 while the mouse was used in the last \(number(TrollActivityScores.mouseIdleSecondsBeforeInactive)) s, then 100 − 2 × idle seconds. keyboard score = the same with \(number(TrollActivityScores.keyboardIdleSecondsBeforeInactive)) s.",
            "- window score = 0 while the window in front matches a distraction keyword (\(TrollDistractionClassifier.defaultDistractionKeywords.joined(separator: ", "))), else 100.",
            "- focus score = 40 % camera + 20 % mouse + 20 % keyboard + 20 % window; with the camera off 33 % mouse + 33 % keyboard + 34 % window.",
            "",
            "Scenarios — when → what Troll does (the user can switch each off):"
        ]
        for careScenario in TrollCareScenario.allCases {
            let offNote = settings.disabledScenarios.contains(careScenario) ? " [switched off]" : ""
            glossaryLines.append("- \(careScenario.title) (\(careScenario.kind.rawValue))\(offNote): \(careScenario.ruleText(settings: settings, napMinutes: napMinutes))")
        }
        glossaryLines += [
            "",
            "When Troll speaks: \"fell asleep\" at once. Break and meal questions and gentle reminders wait while the user is in deep focus (same app, hands busy, \(Int(TrollDeepFocusDetector.minutesInOneAppForDeepFocus)) min) or typing, until a breakpoint (app switch, \(Int(TrollBreakpointDetector.pauseSecondsThatMakeABreakpoint)) s pause, back at the desk) — at most \(settings.maximumFocusHoldMinutes) min. Gentle reminders first appear silently in the pill; Troll says them only if nothing changed \(Int(settings.secondsAfterSilentNoticeBeforeSpeaking / 60)) min later.",
            "Typing as a tired sign: counts only (keys and Delete presses, never which keys). A sign = the last \(Int(TrollTypingFatigueAnalyzer.recentWindowMinutes)) min are at most \(percent(TrollTypingFatigueAnalyzer.slowShareOfUsualSpeed)) of this user's usual speed AND need \(number(TrollTypingFatigueAnalyzer.correctionMultipleOfUsual))× the usual corrections; it counts like a yawn.",
            "brow_eye_gap (dataset only) = eyebrow-to-eye distance ÷ eye width; recorded to learn whether confusion can be read on this user's face. Troll does not act on it.",
            "Windows (fuzzy, last 10 min): switching back and forth between two apps or two tabs is ONE session; scattered = switching fast (1→4 a minute) AND many places (3→7) AND no pair that belongs together. Messaging apps opened again and again are counted.",
            "Stuck = any two of: looking for help (searches, Q&A or AI chats, error pages), going back and forth, correcting much more than usual — held \(settings.stuckMinutesBeforeOffer) min → Troll offers to look at the screen.",
            "Sounds (only when the user switched it on): Apple's on-device sound classifier (log-mel spectrograms) gives sound TYPES every ~0.75 s — never words, nothing recorded. Talking in the room that is not with Troll = a conversation: Troll waits. Talking also means a mouth open is not a yawn. Chewing = eating at the desk. Coughs and sneezes are counted. The classifier has no \"yawn\".",
            "Body (camera body pose, ~3 a second, on this Mac): a stretch = a wrist \(number(TrollBodyGeometry.raisedWristShoulderWidthsAboveShoulders)) shoulder widths above the shoulders (or above the nose) for \(Int(TrollBodyMotionAnalyzer.secondsArmsUpForStretch)) s. Standing = both hips at least \(number(TrollBodyGeometry.standingHipShoulderWidthsBelowShoulders)) shoulder width below the shoulders, or the shoulders \(percent(TrollBodyGeometry.standingShoulderRiseOfPictureHeight)) of the picture above where they are while typing, for \(Int(TrollBodyMotionAnalyzer.secondsStandingBeforeStoodUp)) s; standing counts as away from the desk, so a break can begin. Walking = standing while the shoulders cross \(percent(TrollBodyMotionAnalyzer.walkingSidewaysShareOfPicture)) of the picture within \(Int(TrollBodyMotionAnalyzer.walkingWindowSeconds)) s.",
            "Phone: Apple's built-in image classifier is asked at most once a second, and only while the head is bowed or both hands are together in front of the chest; \"phone\" confidence ≥ \(number(TrollPhoneEvidence.seenFromClassifierConfidence)) = a phone seen. A phone seen in the last \(Int(TrollPhoneEvidence.secondsPhoneSeenStaysRecent)) s makes ONE head-down episode enough for \"still focused?\". A phone held below the camera cannot be seen at all.",
            "Zoned out (recorded only, never acted on): eyes open toward the screen, gaze spread ≤ \(number(TrollZoneOutDetector.stillGazeSpread)) and head still over \(Int(TrollZoneOutDetector.gazeWindowSeconds)) s, hands still, the same window, no video or meeting — for \(Int(TrollZoneOutDetector.secondsBeforeZonedOut)) s. Webcam detection of mind-wandering is uncertain (best ~71 % across tasks in research).",
            "Late night starts at \(TrollDayRhythm.clockText(minute: settings.lateNightStartMinute)): half an hour before the user's usual stopping time, between 21:00 and 23:00 (default 22:00).",
            "",
            "So Troll does not nag: gentle sentences are never closer than \(settings.minutesBetweenNudges) min to each other and never within \(settings.quietMinutesAfterAQuestionBeforeNudges) min after a question; after \(settings.ignoredRemindersBeforeGoingQuiet) \"later\"s in a row the break question stays quiet until a real break.",
            "",
            "Care log — one line per event: time [care:<tag>] sentence | key=value numbers. Tags:"
        ]
        for careLogTag in TrollCareLogTag.allCases {
            glossaryLines.append("- \(careLogTag.rawValue): \(careLogTag.meaning)")
        }
        glossaryLines.append("Numbers on a line: focus (focus score), sitting_min (minutes at the desk), face (yes / no / camera_off), eyes_closed_share, blinks_per_min, distance_cm (estimate).")
        return glossaryLines.joined(separator: "\n")
    }
}
