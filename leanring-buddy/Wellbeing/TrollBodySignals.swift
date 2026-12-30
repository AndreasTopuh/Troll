//
//  TrollBodySignals.swift
//  leanring-buddy
//
//  What the camera sees of the body and of a phone — pure and unit-tested.
//
//  Apple Vision's body pose (19 joints, on this Mac; ~6 ms a frame on M3 Pro)
//  gives the nose, shoulders, elbows, wrists and hips a few times a second.
//  From them: arms raised (a stretch), standing (the torso in view, or the
//  shoulders far above where they are while typing), walking (standing and
//  moving sideways), and both hands together in front of the chest (how a
//  phone is held). Apple's built-in image classifier (1,303 labels, one is
//  "phone") says how sure it is that a phone is in the picture — asked only
//  when the head is down or the hands are together, at most once a second.
//
//  "Zoned out" (staring, melamun) is recorded only, never acted on: the eyes
//  are open toward the screen, the gaze and head hold still, the hands are
//  still and the window does not change for a minute. Research on webcam
//  mind-wandering detection is weak (best ~71 % across tasks, Stewart,
//  Bosch & D'Mello 2017), so the numbers go to the dataset to be checked.
//

import CoreGraphics
import Foundation

// MARK: - One body pose

/// One body pose as points 0…1 from the TOP-left of the picture (smaller y
/// = higher). nil = that joint was not seen clearly.
nonisolated struct TrollBodyReading: Equatable, Sendable {
    let date: Date
    var nose: CGPoint? = nil
    var neck: CGPoint? = nil
    var leftShoulder: CGPoint? = nil
    var rightShoulder: CGPoint? = nil
    var leftElbow: CGPoint? = nil
    var rightElbow: CGPoint? = nil
    var leftWrist: CGPoint? = nil
    var rightWrist: CGPoint? = nil
    var leftHip: CGPoint? = nil
    var rightHip: CGPoint? = nil
    /// The built-in classifier's "phone" confidence for this frame, 0…1 (nil = not asked).
    var phoneConfidence: Double? = nil
    /// Width ÷ height of the picture, for drawing over the camera.
    var imageAspectRatio: Double? = nil

    static func noBody(at date: Date) -> TrollBodyReading { TrollBodyReading(date: date) }

    var isBodyVisible: Bool { leftShoulder != nil && rightShoulder != nil }
}

nonisolated enum TrollBodyGeometry {
    /// A joint counts when Vision is at least this sure of it.
    static let minimumJointConfidence: Float = 0.3
    /// Arms raised: a wrist this many shoulder widths above the shoulders.
    static let raisedWristShoulderWidthsAboveShoulders = 0.5
    /// Standing (far enough to see it): hips this many shoulder widths below the shoulders.
    static let standingHipShoulderWidthsBelowShoulders = 1.0
    /// Standing (close to the camera): shoulders this much of the picture
    /// above where they are while the user types.
    static let standingShoulderRiseOfPictureHeight = 0.15
    /// Phone hold: wrists closer than this many shoulder widths, below the nose.
    static let phoneHoldWristGapInShoulderWidths = 0.7

    static func shoulderWidth(_ bodyReading: TrollBodyReading) -> Double? {
        guard let leftShoulder = bodyReading.leftShoulder, let rightShoulder = bodyReading.rightShoulder else { return nil }
        let shoulderDistance = Double(hypot(leftShoulder.x - rightShoulder.x, leftShoulder.y - rightShoulder.y))
        return shoulderDistance > 0.01 ? shoulderDistance : nil
    }

    static func shoulderMidpoint(_ bodyReading: TrollBodyReading) -> CGPoint? {
        guard let leftShoulder = bodyReading.leftShoulder, let rightShoulder = bodyReading.rightShoulder else { return nil }
        return CGPoint(x: (leftShoulder.x + rightShoulder.x) / 2, y: (leftShoulder.y + rightShoulder.y) / 2)
    }

    /// A wrist well above the shoulders, or above the nose: arms up.
    static func areArmsRaised(_ bodyReading: TrollBodyReading) -> Bool {
        guard let shoulderWidth = shoulderWidth(bodyReading),
              let leftShoulder = bodyReading.leftShoulder, let rightShoulder = bodyReading.rightShoulder else { return false }
        let raisedAboveY = Double(min(leftShoulder.y, rightShoulder.y)) - raisedWristShoulderWidthsAboveShoulders * shoulderWidth
        return [bodyReading.leftWrist, bodyReading.rightWrist].compactMap { $0 }.contains { wrist in
            Double(wrist.y) < raisedAboveY || (bodyReading.nose.map { wrist.y < $0.y } ?? false)
        }
    }

    /// Both hips in view, well below the shoulders: the upright torso of
    /// someone standing back from the laptop (seated, the desk hides the hips).
    static func isTorsoUprightInView(_ bodyReading: TrollBodyReading) -> Bool {
        guard let shoulderWidth = shoulderWidth(bodyReading), let shoulderMidpoint = shoulderMidpoint(bodyReading),
              let leftHip = bodyReading.leftHip, let rightHip = bodyReading.rightHip else { return false }
        let hipMidpointY = Double(leftHip.y + rightHip.y) / 2
        return hipMidpointY - Double(shoulderMidpoint.y) >= standingHipShoulderWidthsBelowShoulders * shoulderWidth
    }

    /// Both wrists in front of the chest, close together, below the nose and
    /// between the shoulders: how a phone (or a small object) is held.
    static func areHandsTogetherInFrontOfChest(_ bodyReading: TrollBodyReading) -> Bool {
        guard let shoulderWidth = shoulderWidth(bodyReading),
              let leftShoulder = bodyReading.leftShoulder, let rightShoulder = bodyReading.rightShoulder,
              let leftWrist = bodyReading.leftWrist, let rightWrist = bodyReading.rightWrist else { return false }
        let wristGap = Double(hypot(leftWrist.x - rightWrist.x, leftWrist.y - rightWrist.y))
        let shouldersLeftX = min(leftShoulder.x, rightShoulder.x)
        let shouldersRightX = max(leftShoulder.x, rightShoulder.x)
        let wristMidpoint = CGPoint(x: (leftWrist.x + rightWrist.x) / 2, y: (leftWrist.y + rightWrist.y) / 2)
        let isBelowTheFace = bodyReading.nose.map { wristMidpoint.y > $0.y } ?? (wristMidpoint.y > max(leftShoulder.y, rightShoulder.y))
        return wristGap <= phoneHoldWristGapInShoulderWidths * shoulderWidth
            && wristMidpoint.x >= shouldersLeftX && wristMidpoint.x <= shouldersRightX
            && isBelowTheFace
    }
}

// MARK: - Stretching, standing, walking

nonisolated enum TrollBodyMotionEvent: Equatable, Sendable {
    /// Arms up long enough to be a stretch (seconds so far).
    case stretched(seconds: Double)
    case stoodUp
    /// Standing ended (seconds standing).
    case satDown(standingSeconds: Double)
    /// Standing and moving across the picture.
    case walking
}

/// Turns body poses into moments: a stretch, standing up, walking, sitting
/// down. Learns where the shoulders are while the user types (seated).
nonisolated struct TrollBodyMotionAnalyzer: Sendable {
    static let secondsArmsUpForStretch: TimeInterval = 3
    static let secondsBetweenStretches: TimeInterval = 60
    static let secondsStandingBeforeStoodUp: TimeInterval = 2
    static let secondsNotStandingBeforeSatDown: TimeInterval = 3
    /// Walking: the shoulders moved this share of the picture's width within `walkingWindowSeconds`.
    static let walkingSidewaysShareOfPicture = 0.15
    static let walkingWindowSeconds: TimeInterval = 3
    static let seatedShoulderReadingsKept = 200
    static let seatedShoulderReadingsNeeded = 20

    private var seatedShoulderHeights: [Double] = []
    private var armsUpSince: Date?
    private var hasReportedThisStretch = false
    private var lastStretchDate: Date?
    private var standingCandidateSince: Date?
    private var notStandingSince: Date?
    private(set) var standingSince: Date?
    private var hasReportedWalkingWhileStanding = false
    private var recentShoulderPositions: [(date: Date, x: Double)] = []
    private(set) var areArmsRaisedNow = false

    var isStanding: Bool { standingSince != nil }

    /// Where the shoulders are while typing (median), nil until learned.
    var seatedShoulderHeight: Double? {
        guard seatedShoulderHeights.count >= Self.seatedShoulderReadingsNeeded else { return nil }
        return seatedShoulderHeights.sorted()[seatedShoulderHeights.count / 2]
    }

    /// Standing now: the torso in view, or the shoulders far above their seated place.
    func looksStanding(_ bodyReading: TrollBodyReading) -> Bool {
        if TrollBodyGeometry.isTorsoUprightInView(bodyReading) { return true }
        guard let seatedShoulderHeight, let shoulderMidpoint = TrollBodyGeometry.shoulderMidpoint(bodyReading) else { return false }
        return Double(shoulderMidpoint.y) <= seatedShoulderHeight - TrollBodyGeometry.standingShoulderRiseOfPictureHeight
    }

    /// `isInputActive`: a key or the mouse in the last seconds — the user is seated at the keyboard.
    mutating func update(_ bodyReading: TrollBodyReading, isInputActive: Bool) -> [TrollBodyMotionEvent] {
        let readingDate = bodyReading.date
        var events: [TrollBodyMotionEvent] = []

        if isInputActive, let shoulderMidpoint = TrollBodyGeometry.shoulderMidpoint(bodyReading),
           !TrollBodyGeometry.isTorsoUprightInView(bodyReading) {
            seatedShoulderHeights.append(Double(shoulderMidpoint.y))
            if seatedShoulderHeights.count > Self.seatedShoulderReadingsKept {
                seatedShoulderHeights.removeFirst(seatedShoulderHeights.count - Self.seatedShoulderReadingsKept)
            }
        }

        // A stretch: arms up for 3 s, reported once per raise, at most once a minute.
        areArmsRaisedNow = TrollBodyGeometry.areArmsRaised(bodyReading)
        if areArmsRaisedNow {
            let raisedSince = armsUpSince ?? readingDate
            armsUpSince = raisedSince
            let raisedSeconds = readingDate.timeIntervalSince(raisedSince)
            if !hasReportedThisStretch, raisedSeconds >= Self.secondsArmsUpForStretch,
               lastStretchDate.map({ readingDate.timeIntervalSince($0) >= Self.secondsBetweenStretches }) ?? true {
                hasReportedThisStretch = true
                lastStretchDate = readingDate
                events.append(.stretched(seconds: raisedSeconds))
            }
        } else {
            armsUpSince = nil
            hasReportedThisStretch = false
        }

        // Standing: confirmed after 2 s; over after 3 s of not looking like it.
        if looksStanding(bodyReading) {
            notStandingSince = nil
            let candidateSince = standingCandidateSince ?? readingDate
            standingCandidateSince = candidateSince
            if standingSince == nil, readingDate.timeIntervalSince(candidateSince) >= Self.secondsStandingBeforeStoodUp {
                standingSince = candidateSince
                hasReportedWalkingWhileStanding = false
                events.append(.stoodUp)
            }
        } else {
            standingCandidateSince = nil
            if let standingSince {
                let notStandingStart = notStandingSince ?? readingDate
                notStandingSince = notStandingStart
                if readingDate.timeIntervalSince(notStandingStart) >= Self.secondsNotStandingBeforeSatDown {
                    events.append(.satDown(standingSeconds: notStandingStart.timeIntervalSince(standingSince)))
                    self.standingSince = nil
                    notStandingSince = nil
                }
            }
        }

        // Walking: standing, and the shoulders crossed part of the picture.
        if let shoulderMidpoint = TrollBodyGeometry.shoulderMidpoint(bodyReading) {
            recentShoulderPositions.append((readingDate, Double(shoulderMidpoint.x)))
        }
        recentShoulderPositions.removeAll { readingDate.timeIntervalSince($0.date) > Self.walkingWindowSeconds }
        if isStanding, !hasReportedWalkingWhileStanding,
           let lowestX = recentShoulderPositions.map(\.x).min(), let highestX = recentShoulderPositions.map(\.x).max(),
           highestX - lowestX >= Self.walkingSidewaysShareOfPicture {
            hasReportedWalkingWhileStanding = true
            events.append(.walking)
        }
        return events
    }
}

// MARK: - A phone in the hands

nonisolated enum TrollPhoneEvidence {
    /// The built-in classifier's "phone" confidence that counts as a phone seen.
    static let seenFromClassifierConfidence = 0.4
    static let secondsBetweenClassifications: TimeInterval = 1
    /// The head counts as bowed (the camera alone) from this pitch.
    static let bowedHeadPitchInRadians = 0.25
    /// A phone seen this recently strengthens the "on your phone?" check.
    static let secondsPhoneSeenStaysRecent: TimeInterval = 30

    /// Ask the classifier only in the moments a phone is likely, and not too often.
    static func shouldClassify(headPitchInRadians: Double?, areHandsTogether: Bool, secondsSinceLastClassification: TimeInterval) -> Bool {
        guard secondsSinceLastClassification >= secondsBetweenClassifications else { return false }
        let isHeadBowed = (headPitchInRadians ?? 0) >= bowedHeadPitchInRadians
        return isHeadBowed || areHandsTogether
    }

    static func isPhoneSeen(phoneConfidence: Double?) -> Bool {
        (phoneConfidence ?? 0) >= seenFromClassifierConfidence
    }
}

// MARK: - Zoned out (recorded only)

nonisolated enum TrollZoneOutEvent: Equatable, Sendable {
    case started
    /// The stare ended (its whole length).
    case ended(seconds: Double)
}

/// Eyes open toward the screen, gaze and head still, hands still, the same
/// window, no video or meeting — for a minute. Fed with every face reading
/// (gaze) and with every check (hands, window).
nonisolated struct TrollZoneOutDetector: Sendable {
    static let secondsBeforeZonedOut: TimeInterval = 60
    static let gazeWindowSeconds: TimeInterval = 20
    /// Gaze "still": the spread (standard deviation) of the gaze ratio over
    /// the window stays under this. Provisional — the measured spread goes to
    /// the dataset so it can be checked against what the user says.
    static let stillGazeSpread = 0.03
    static let stillHeadSpreadInRadians = 0.05
    static let minimumGazeSamples = 20

    private var recentLooks: [(date: Date, gazeRatio: Double, headYaw: Double, headPitch: Double)] = []
    private var candidateSince: Date?
    private(set) var zonedOutSince: Date?

    var isZonedOut: Bool { zonedOutSince != nil }

    /// Every analysed camera frame with open eyes facing the screen.
    mutating func recordLook(date: Date, gazeRatio: Double?, headYawInRadians: Double?, headPitchInRadians: Double?, areEyesOpen: Bool) {
        if let gazeRatio, areEyesOpen {
            recentLooks.append((date, gazeRatio, headYawInRadians ?? 0, headPitchInRadians ?? 0))
        }
        recentLooks.removeAll { date.timeIntervalSince($0.date) > Self.gazeWindowSeconds }
    }

    /// Standard deviation of the gaze ratio over the last 20 s (nil = too few looks).
    func gazeSpread(at date: Date) -> Double? {
        let gazeValues = recentLooks.filter { date.timeIntervalSince($0.date) <= Self.gazeWindowSeconds }.map(\.gazeRatio)
        guard gazeValues.count >= Self.minimumGazeSamples else { return nil }
        return Self.standardDeviation(gazeValues)
    }

    private func headSpread(at date: Date) -> Double? {
        let windowLooks = recentLooks.filter { date.timeIntervalSince($0.date) <= Self.gazeWindowSeconds }
        guard windowLooks.count >= Self.minimumGazeSamples else { return nil }
        return max(Self.standardDeviation(windowLooks.map(\.headYaw)), Self.standardDeviation(windowLooks.map(\.headPitch)))
    }

    private static func standardDeviation(_ values: [Double]) -> Double {
        let mean = values.reduce(0, +) / Double(values.count)
        return (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
    }

    /// Every check (5 s). `didFrontWindowChange`: the app or window title changed since the last check.
    mutating func update(date: Date, isFaceTowardScreen: Bool, idleSeconds: TimeInterval, didFrontWindowChange: Bool, isVideoOrMeetingInFront: Bool) -> TrollZoneOutEvent? {
        let isStill = (gazeSpread(at: date).map { $0 <= Self.stillGazeSpread } ?? false)
            && (headSpread(at: date).map { $0 <= Self.stillHeadSpreadInRadians } ?? false)
        let isCandidate = isFaceTowardScreen && isStill && idleSeconds >= 5 && !didFrontWindowChange && !isVideoOrMeetingInFront
        guard isCandidate else {
            candidateSince = nil
            if let zonedOutSince {
                self.zonedOutSince = nil
                return .ended(seconds: date.timeIntervalSince(zonedOutSince))
            }
            return nil
        }
        let candidateStart = candidateSince ?? date
        candidateSince = candidateStart
        if zonedOutSince == nil, date.timeIntervalSince(candidateStart) >= Self.secondsBeforeZonedOut {
            zonedOutSince = candidateStart
            return .started
        }
        return nil
    }
}
