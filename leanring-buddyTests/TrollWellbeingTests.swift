//
//  TrollWellbeingTests.swift
//  leanring-buddyTests
//
//  Rules of Wellbeing/TrollWellbeingLogic.swift: TrackerMode's attention
//  score and drowsiness levels, the break coach, the app time tracker and
//  the spoken-text helpers.
//

import CoreGraphics
import Foundation
import Testing
@testable import leanring_buddy

struct TrollWellbeingTests {
    private let startDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func openFace(at date: Date, eyeOpenness: Double = 0.30) -> TrollFaceReading {
        TrollFaceReading(
            date: date,
            isFaceVisible: true,
            eyeOpenness: eyeOpenness,
            gazeRatio: 0.5,
            headYawInRadians: 0,
            headPitchInRadians: 0,
            faceCenterFromTopLeft: CGPoint(x: 0.5, y: 0.4)
        )
    }

    /// 40 open-eye frames at 8 fps so the analyzer knows this face's open-eye level.
    private func analyzerWithOpenEyeLevel() -> (TrollAttentionAnalyzer, Date) {
        var attentionAnalyzer = TrollAttentionAnalyzer()
        var frameDate = startDate
        for _ in 0..<TrollAttentionAnalyzer.readingsNeededForOpenEyeLevel {
            _ = attentionAnalyzer.analyze(openFace(at: frameDate))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        return (attentionAnalyzer, frameDate)
    }

    private func sample(
        minute: Double,
        idleSeconds: TimeInterval = 2,
        isFaceVisible: Bool? = nil,
        isScreenLocked: Bool = false,
        newDrowsinessLevels: [TrollDrowsinessLevel] = [],
        canInterruptNow: Bool = true
    ) -> TrollWellbeingSample {
        TrollWellbeingSample(
            date: startDate.addingTimeInterval(minute * 60),
            secondsSinceLastKeyboardOrMouseInput: idleSeconds,
            isScreenLocked: isScreenLocked,
            isFaceVisible: isFaceVisible,
            newDrowsinessLevels: newDrowsinessLevels,
            canInterruptNow: canInterruptNow
        )
    }

    // MARK: - Attention score (TrackerMode attention.py)

    @Test func attentionScoreMatchesTrackerModePoints() {
        // 40 + 15 eyes + 20 gaze + 20 head + 10 centred + 5 blinks = 110 → capped at 100.
        #expect(TrollAttentionAnalyzer.attentionScore(areEyesOpen: true, gazeDirection: .center, headPose: .forward, isFaceCentered: true, blinksPerMinute: 15) == 100)
        // 40 − 15 + 5 − 10 + 0 + 0 = 20.
        #expect(TrollAttentionAnalyzer.attentionScore(areEyesOpen: false, gazeDirection: .left, headPose: .lookingDown, isFaceCentered: false, blinksPerMinute: 0) == 20)
        // 40 + 15 + 5 + 5 + 0 − 5 = 60 (too many blinks).
        #expect(TrollAttentionAnalyzer.attentionScore(areEyesOpen: true, gazeDirection: .right, headPose: .turnedAside, isFaceCentered: false, blinksPerMinute: 40) == 60)
    }

    @Test func missingFaceScoreDropsByTwoPerFrame() {
        var attentionAnalyzer = TrollAttentionAnalyzer()
        #expect(attentionAnalyzer.analyze(.noFace(at: startDate)).attentionScore == 18)
        #expect(attentionAnalyzer.analyze(.noFace(at: startDate.addingTimeInterval(0.1))).attentionScore == 16)
        #expect(attentionAnalyzer.analyze(openFace(at: startDate.addingTimeInterval(0.2))).isFaceVisible)
    }

    @Test func eyesAreNotJudgedBeforeTheOpenEyeLevelIsKnown() {
        var attentionAnalyzer = TrollAttentionAnalyzer()
        // A very low first reading must not count as closed eyes (fixed thresholds misjudge some faces).
        let firstResult = attentionAnalyzer.analyze(openFace(at: startDate, eyeOpenness: 0.05))
        #expect(firstResult.areEyesOpen)
        #expect(firstResult.drowsiness == .none)
    }

    @Test func eyeClosureReachesDrowsyMicrosleepAndDeepSleepOnce() {
        var (attentionAnalyzer, frameDate) = analyzerWithOpenEyeLevel()
        var newlyReachedLevels: [TrollDrowsinessLevel] = []
        var lastResult: TrollAttentionResult?
        // 62 seconds of closed eyes at 8 fps.
        for _ in 0..<(62 * 8) {
            let closedResult = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 0.08))
            if let newlyReachedDrowsiness = closedResult.newlyReachedDrowsiness { newlyReachedLevels.append(newlyReachedDrowsiness) }
            lastResult = closedResult
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(newlyReachedLevels == [.drowsy, .microsleep, .deepSleep])
        #expect(lastResult?.drowsiness == .deepSleep)
        #expect(lastResult?.areEyesOpen == false)
        // Opening the eyes ends the closure.
        let reopenedResult = attentionAnalyzer.analyze(openFace(at: frameDate))
        #expect(reopenedResult.areEyesOpen)
        #expect(reopenedResult.drowsiness == .none)
    }

    @Test func narrowEyesWhileLookingDownAreNotSleep() {
        var (attentionAnalyzer, frameDate) = analyzerWithOpenEyeLevel()
        var newlyReachedLevels: [TrollDrowsinessLevel] = []
        // 90 seconds looking down at a phone: eyes look narrow from the camera.
        for _ in 0..<(90 * 8) {
            let lookingDownReading = TrollFaceReading(
                date: frameDate, isFaceVisible: true, eyeOpenness: 0.08, gazeRatio: 0.5,
                headYawInRadians: 0, headPitchInRadians: 0.5, faceCenterFromTopLeft: CGPoint(x: 0.5, y: 0.4)
            )
            let lookingDownResult = attentionAnalyzer.analyze(lookingDownReading)
            if let newlyReachedDrowsiness = lookingDownResult.newlyReachedDrowsiness { newlyReachedLevels.append(newlyReachedDrowsiness) }
            #expect(lookingDownResult.headPose == .lookingDown)
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(newlyReachedLevels.isEmpty)
    }

    @Test func usualHeadAngleRecoversFromAFirstFrameLookingDown() {
        var attentionAnalyzer = TrollAttentionAnalyzer()
        var frameDate = startDate
        let firstReading = TrollFaceReading(
            date: frameDate, isFaceVisible: true, eyeOpenness: 0.3, gazeRatio: 0.5,
            headYawInRadians: 0, headPitchInRadians: 0.45, faceCenterFromTopLeft: CGPoint(x: 0.5, y: 0.4)
        )
        _ = attentionAnalyzer.analyze(firstReading)
        // Then 3 minutes looking straight at the screen.
        var lastHeadPose = TrollHeadPose.unknown
        for _ in 0..<(180 * 8) {
            frameDate = frameDate.addingTimeInterval(0.125)
            lastHeadPose = attentionAnalyzer.analyze(openFace(at: frameDate)).headPose
        }
        #expect(lastHeadPose == .forward)
    }

    @Test func aYawnIsAWideMouthHeldForTwoSecondsNotASmile() {
        var (attentionAnalyzer, frameDate) = analyzerWithOpenEyeLevel()
        func faceWithMouth(_ mouthOpenness: Double, at date: Date) -> TrollFaceReading {
            var faceReading = openFace(at: date)
            faceReading.mouthOpenness = mouthOpenness
            return faceReading
        }
        // A broad smile (0.31, measured on steve.jpg) for 5 s: no yawn.
        var yawnCount = 0
        for _ in 0..<40 {
            if attentionAnalyzer.analyze(faceWithMouth(0.31, at: frameDate)).newlyDetectedYawn { yawnCount += 1 }
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(yawnCount == 0)
        // Talking: wide for 1 s only: no yawn.
        for _ in 0..<8 {
            if attentionAnalyzer.analyze(faceWithMouth(0.6, at: frameDate)).newlyDetectedYawn { yawnCount += 1 }
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        _ = attentionAnalyzer.analyze(faceWithMouth(0.05, at: frameDate))
        frameDate = frameDate.addingTimeInterval(0.125)
        #expect(yawnCount == 0)
        // A real yawn: wide for 4 s → exactly one yawn.
        for _ in 0..<32 {
            if attentionAnalyzer.analyze(faceWithMouth(0.6, at: frameDate)).newlyDetectedYawn { yawnCount += 1 }
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(yawnCount == 1)
    }

    @Test func eyesClosedShareOfTheLastMinuteIsMeasured() {
        var (attentionAnalyzer, frameDate) = analyzerWithOpenEyeLevel()
        var lastResult: TrollAttentionResult?
        // 48 s open, 12 s closed → 20 % of the minute.
        for frameIndex in 0..<480 {
            let eyeOpenness = frameIndex < 384 ? 0.30 : 0.08
            lastResult = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: eyeOpenness))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        let eyesClosedShare = lastResult?.eyesClosedShareLastMinute ?? 0
        #expect(eyesClosedShare > 0.18 && eyesClosedShare < 0.22)
    }

    @Test func lookingDownTimeIsMeasured() {
        var (attentionAnalyzer, frameDate) = analyzerWithOpenEyeLevel()
        var lastResult: TrollAttentionResult?
        for _ in 0..<(20 * 8) {
            let lookingDownReading = TrollFaceReading(
                date: frameDate, isFaceVisible: true, eyeOpenness: 0.2, gazeRatio: 0.5,
                headYawInRadians: 0, headPitchInRadians: 0.5, faceCenterFromTopLeft: CGPoint(x: 0.5, y: 0.4)
            )
            lastResult = attentionAnalyzer.analyze(lookingDownReading)
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect((lastResult?.lookingDownSeconds ?? 0) > 19)
        #expect(attentionAnalyzer.analyze(openFace(at: frameDate)).lookingDownSeconds == 0)
    }

    @Test func aClosureReportsItsTotalLengthWhenTheEyesOpenAgain() {
        var (attentionAnalyzer, frameDate) = analyzerWithOpenEyeLevel()
        var endedClosureLengths: [TimeInterval] = []
        func feed(eyeOpenness: Double, seconds: Double) {
            for _ in 0..<Int(seconds * 8) {
                if let endedSeconds = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: eyeOpenness)).endedEyeClosureSeconds {
                    endedClosureLengths.append(endedSeconds)
                }
                frameDate = frameDate.addingTimeInterval(0.125)
            }
        }
        // Closed 6 s, open 2 s, closed 12 s, open 2 s, a 0.25 s blink, open 1 s.
        feed(eyeOpenness: 0.08, seconds: 6)
        feed(eyeOpenness: 0.30, seconds: 2)
        feed(eyeOpenness: 0.08, seconds: 12)
        feed(eyeOpenness: 0.30, seconds: 2)
        feed(eyeOpenness: 0.08, seconds: 0.25)
        feed(eyeOpenness: 0.30, seconds: 1)
        // Two closures reported with their real lengths; the blink is not.
        #expect(endedClosureLengths.count == 2)
        #expect(abs((endedClosureLengths.first ?? 0) - 5.875) < 0.01)
        #expect(abs((endedClosureLengths.last ?? 0) - 11.875) < 0.01)
    }

    @Test func aClosureAlsoEndsWhenTheFaceDisappears() {
        var (attentionAnalyzer, frameDate) = analyzerWithOpenEyeLevel()
        for _ in 0..<(4 * 8) {
            _ = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 0.08))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        let faceGoneResult = attentionAnalyzer.analyze(.noFace(at: frameDate))
        #expect(abs((faceGoneResult.endedEyeClosureSeconds ?? 0) - 3.875) < 0.01)
    }

    @Test func shortBlinkIsCountedButIsNotDrowsiness() {
        var (attentionAnalyzer, frameDate) = analyzerWithOpenEyeLevel()
        let blinkResult = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 0.08))
        #expect(!blinkResult.areEyesOpen)
        #expect(blinkResult.drowsiness == .none)
        #expect(blinkResult.newlyReachedDrowsiness == nil)
        frameDate = frameDate.addingTimeInterval(0.125)
        let afterBlinkResult = attentionAnalyzer.analyze(openFace(at: frameDate))
        #expect(afterBlinkResult.areEyesOpen)
        #expect(afterBlinkResult.blinksPerMinute > 0)
    }

    @Test func faceGeometryMeasuresEyeOpennessAndGaze() {
        let eyeOutline = [CGPoint(x: 0, y: 5), CGPoint(x: 10, y: 8), CGPoint(x: 20, y: 5), CGPoint(x: 10, y: 2)]
        #expect(TrollFaceGeometry.eyeOpenness(eyeOutlinePoints: eyeOutline) == 0.3)
        #expect(TrollFaceGeometry.eyeOpenness(eyeOutlinePoints: Array(eyeOutline.prefix(2))) == nil)
        #expect(TrollFaceGeometry.gazeRatio(eyeOutlinePoints: eyeOutline, pupil: CGPoint(x: 10, y: 5)) == 0.5)
        #expect(TrollFaceGeometry.gazeRatio(eyeOutlinePoints: eyeOutline, pupil: CGPoint(x: 5, y: 5)) == 0.25)
    }

    // MARK: - Break coach

    @Test func sittingReminderComesOnceAtTheLimitThenSnoozes() {
        var wellbeingCoach = TrollWellbeingCoach()
        #expect(wellbeingCoach.ingest(sample(minute: 0)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 29)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 30)) == [.careReminderDue(.sittingTooLong(minutes: 30))])
        // While the question is open: nothing more.
        #expect(wellbeingCoach.ingest(sample(minute: 30.5)).isEmpty)
        wellbeingCoach.recordReminderAnswer(acceptedBreak: false, at: startDate.addingTimeInterval(31 * 60))
        #expect(wellbeingCoach.ingest(sample(minute: 40)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 41)) == [.careReminderDue(.sittingTooLong(minutes: 41))])
    }

    @Test func threeLatersInARowMakeTrollQuietUntilARealBreak() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0))
        var reminderMinute = 30.0
        for _ in 0..<3 {
            #expect(wellbeingCoach.ingest(sample(minute: reminderMinute)).count == 1)
            wellbeingCoach.recordReminderAnswer(acceptedBreak: false, at: startDate.addingTimeInterval(reminderMinute * 60))
            reminderMinute += 10
        }
        #expect(wellbeingCoach.ingest(sample(minute: 90)).isEmpty)
        // A real break (5 min idle, no camera) resets everything.
        #expect(wellbeingCoach.ingest(sample(minute: 95, idleSeconds: 300)) == [.breakStarted])
        #expect(wellbeingCoach.ingest(sample(minute: 100, idleSeconds: 1)) == [.breakEnded(awayMinutes: 10)])
        #expect(wellbeingCoach.ingest(sample(minute: 130)) == [.careReminderDue(.sittingTooLong(minutes: 30))])
    }

    @Test func noReminderWhileTrollIsBusyOrInAMeeting() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0))
        #expect(wellbeingCoach.ingest(sample(minute: 35, canInterruptNow: false)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 36)) == [.careReminderDue(.sittingTooLong(minutes: 36))])
        // A postponed reminder comes back after 5 minutes and is not counted as ignored.
        wellbeingCoach.postponeReminder(at: startDate.addingTimeInterval(36 * 60))
        #expect(wellbeingCoach.ignoredRemindersInARow == 0)
        #expect(wellbeingCoach.ingest(sample(minute: 40)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 41)).count == 1)
    }

    @Test func noReminderToAnEmptyRoom() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0))
        // 2 minutes idle (not yet a break without the camera) → nobody to talk to.
        #expect(wellbeingCoach.ingest(sample(minute: 31, idleSeconds: 120)).isEmpty)
    }

    @Test func withCameraWatchingAVideoIsNotABreak() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        // 10 minutes without touching anything, but the face is there.
        #expect(wellbeingCoach.ingest(sample(minute: 10, idleSeconds: 600, isFaceVisible: true)).isEmpty)
        #expect(!wellbeingCoach.isOnBreak)
        #expect(wellbeingCoach.sittingMinutes(at: startDate.addingTimeInterval(10 * 60)) == 10)
    }

    @Test func withCameraLeavingTheDeskIsABreak() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        #expect(wellbeingCoach.ingest(sample(minute: 20, idleSeconds: 30, isFaceVisible: false)).isEmpty)
        // Seen as "stepped away" right away; a break only after 2 minutes.
        #expect(wellbeingCoach.ingest(sample(minute: 21, idleSeconds: 90, isFaceVisible: false)) == [.userSteppedAway])
        #expect(wellbeingCoach.ingest(sample(minute: 22, idleSeconds: 150, isFaceVisible: false)) == [.breakStarted])
        #expect(wellbeingCoach.ingest(sample(minute: 30, idleSeconds: 600, isFaceVisible: true)) == [.userCameBack(awaySeconds: 600), .breakEnded(awayMinutes: 10)])
        #expect(wellbeingCoach.sittingMinutes(at: startDate.addingTimeInterval(30 * 60)) == 0)
    }

    @Test func steppingAwayIsNoticedWithinSecondsAndComingBackToo() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        // Face gone 5 s: not yet.
        #expect(wellbeingCoach.ingest(sample(minute: 1, idleSeconds: 5, isFaceVisible: false)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 1 + 5.0 / 60, idleSeconds: 10, isFaceVisible: false)).isEmpty)
        // 10 s gone and no input: stepped away (once).
        #expect(wellbeingCoach.ingest(sample(minute: 1 + 10.0 / 60, idleSeconds: 15, isFaceVisible: false)) == [.userSteppedAway])
        #expect(wellbeingCoach.ingest(sample(minute: 1.5, idleSeconds: 35, isFaceVisible: false)).isEmpty)
        // Back after ~70 s, before it became a break.
        #expect(wellbeingCoach.ingest(sample(minute: 1 + 70.0 / 60, idleSeconds: 75, isFaceVisible: true)) == [.userCameBack(awaySeconds: 70)])
        #expect(!wellbeingCoach.isOnBreak)
    }

    @Test func typingWithTheFaceHiddenIsNotSteppingAway() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        // Bad light: no face found, but the user keeps typing.
        _ = wellbeingCoach.ingest(sample(minute: 1, idleSeconds: 1, isFaceVisible: false))
        #expect(wellbeingCoach.ingest(sample(minute: 1.5, idleSeconds: 2, isFaceVisible: false)).isEmpty)
        #expect(wellbeingCoach.steppedAwaySince == nil)
    }

    @Test func welcomeBackNamesTheMinutesAndTheNote() {
        #expect(TrollCareMessageWriter.welcomeBackAfterSteppingAwaySentence(awaySeconds: 70, leftOffNote: nil, replyInIndonesian: false) == "Welcome back, sir. You were away about a minute.")
        #expect(TrollCareMessageWriter.welcomeBackAfterSteppingAwaySentence(awaySeconds: 190, leftOffNote: "You were in Code — TrollAgent.swift.", replyInIndonesian: false) == "Welcome back, sir. You were away 3 minutes. Before you left: You were in Code — TrollAgent.swift.")
        #expect(TrollCareMessageWriter.welcomeBackAfterSteppingAwaySentence(awaySeconds: 300, leftOffNote: nil, replyInIndonesian: true) == "Selamat datang kembali, Pak. Tadi pergi 5 menit.")
    }

    @Test func lockedScreenCountsAsABreakAfterAMinute() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0))
        #expect(wellbeingCoach.ingest(sample(minute: 10, idleSeconds: 30, isScreenLocked: true)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 11, idleSeconds: 90, isScreenLocked: true)) == [.breakStarted])
    }

    @Test func firstTiredSignIsOnlyNotedTheSecondIsAsked() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        // 1st eye closure > 3 s: noted, no question (a long blink happens).
        #expect(wellbeingCoach.ingest(sample(minute: 1, isFaceVisible: true, newDrowsinessLevels: [.drowsy])).isEmpty)
        #expect(wellbeingCoach.drowsyEpisodeCount(at: startDate.addingTimeInterval(60)) == 1)
        // 2nd within 10 minutes: "are you tired?" with a nap offer.
        #expect(wellbeingCoach.ingest(sample(minute: 3, isFaceVisible: true, newDrowsinessLevels: [.drowsy])) == [.careReminderDue(.lookingTired(eyeClosures: 2, yawns: 0))])
        wellbeingCoach.finishCheck()
        // Within 5 minutes: more signs, no new question.
        #expect(wellbeingCoach.ingest(sample(minute: 4, isFaceVisible: true, newDrowsinessLevels: [.drowsy])).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 5, isFaceVisible: true, newDrowsinessLevels: [.drowsy])).isEmpty)
        // After 5 minutes, two new unasked signs → asked again.
        #expect(wellbeingCoach.ingest(sample(minute: 8.5, isFaceVisible: true, newDrowsinessLevels: [.drowsy])) == [.careReminderDue(.lookingTired(eyeClosures: 5, yawns: 0))])
    }

    @Test func aYawnAndAnEyeClosureAreTwoTiredSigns() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        var yawnSample = sample(minute: 1, isFaceVisible: true)
        yawnSample.newYawns = 1
        #expect(wellbeingCoach.ingest(yawnSample).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 2, isFaceVisible: true, newDrowsinessLevels: [.drowsy])) == [.careReminderDue(.lookingTired(eyeClosures: 1, yawns: 1))])
        #expect(wellbeingCoach.yawnCount(at: startDate.addingTimeInterval(120)) == 1)
    }

    @Test func anOldTiredSignIsNotAskedAboutLater() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        // Two closures while Troll was busy...
        _ = wellbeingCoach.ingest(sample(minute: 1, isFaceVisible: true, newDrowsinessLevels: [.drowsy], canInterruptNow: false))
        #expect(wellbeingCoach.ingest(sample(minute: 1.5, isFaceVisible: true, newDrowsinessLevels: [.drowsy], canInterruptNow: false)).isEmpty)
        // ...and two minutes later they are stale.
        #expect(wellbeingCoach.ingest(sample(minute: 3.5, isFaceVisible: true)).isEmpty)
    }

    @Test func tiredSignsOlderThanTenMinutesDoNotCount() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        _ = wellbeingCoach.ingest(sample(minute: 1, isFaceVisible: true, newDrowsinessLevels: [.drowsy]))
        // 13 minutes later: this is again a "first" sign — only noted.
        #expect(wellbeingCoach.ingest(sample(minute: 14, isFaceVisible: true, newDrowsinessLevels: [.drowsy])).isEmpty)
        #expect(wellbeingCoach.drowsyEpisodeCount(at: startDate.addingTimeInterval(14 * 60)) == 1)
    }

    @Test func lookingDownTwiceWithoutTypingAsksIfStillFocused() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        func lookingDownSample(minute: Double, lookingDownSeconds: TimeInterval, idleSeconds: TimeInterval) -> TrollWellbeingSample {
            var lookingDown = sample(minute: minute, idleSeconds: idleSeconds, isFaceVisible: true)
            lookingDown.lookingDownSeconds = lookingDownSeconds
            return lookingDown
        }
        // 1st episode: 20 s head down, hands off → noted.
        #expect(wellbeingCoach.ingest(lookingDownSample(minute: 2, lookingDownSeconds: 20, idleSeconds: 25)).isEmpty)
        // Still the same episode a few seconds later → not counted twice.
        #expect(wellbeingCoach.ingest(lookingDownSample(minute: 2.1, lookingDownSeconds: 26, idleSeconds: 31)).isEmpty)
        #expect(wellbeingCoach.lookingDownEpisodeCount(at: startDate.addingTimeInterval(130)) == 1)
        // Head up, back to work.
        _ = wellbeingCoach.ingest(sample(minute: 3, idleSeconds: 1, isFaceVisible: true))
        // 2nd episode → "are you still focused?"
        #expect(wellbeingCoach.ingest(lookingDownSample(minute: 6, lookingDownSeconds: 16, idleSeconds: 20)) == [.careReminderDue(.lookingDownOften(episodes: 2))])
    }

    @Test func typingWhileLookingDownIsWorkNotPhone() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        var typingSample = sample(minute: 2, idleSeconds: 1, isFaceVisible: true)
        typingSample.lookingDownSeconds = 40
        #expect(wellbeingCoach.ingest(typingSample).isEmpty)
        #expect(wellbeingCoach.lookingDownEpisodeCount(at: startDate.addingTimeInterval(120)) == 0)
    }

    @Test func napSilencesEverythingThenWakesTheUser() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        wellbeingCoach.startNap(at: startDate.addingTimeInterval(60 * 60), minutes: 5)
        #expect(wellbeingCoach.isNapping)
        // Eyes closed for minutes during the nap: no questions, no break logic.
        #expect(wellbeingCoach.ingest(sample(minute: 62, idleSeconds: 120, isFaceVisible: true, newDrowsinessLevels: [.drowsy, .microsleep])).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 64.9, idleSeconds: 290, isFaceVisible: true)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 65, idleSeconds: 300, isFaceVisible: true)) == [.napOver])
        #expect(!wellbeingCoach.isNapping)
        // The nap was a rest: sitting time starts again.
        #expect(wellbeingCoach.sittingMinutes(at: startDate.addingTimeInterval(65 * 60)) == 0)
    }

    @Test func lateAtNightWithNothingPlannedTrollSuggestsStopping() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Jakarta")!
        let lateNight = calendar.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 23, minute: 10))!
        let afternoon = calendar.date(from: DateComponents(year: 2026, month: 11, day: 15, hour: 15, minute: 0))!
        let tired = TrollCareReason.lookingTired(eyeClosures: 2, yawns: 0)
        #expect(TrollCarePolicy.reasonConsideringTheTime(tired, now: lateNight, upcomingEventCount: 0, lastLateNightSuggestionDate: nil, calendar: calendar) == .lateNightStop(sawTiredness: true))
        #expect(TrollCarePolicy.reasonConsideringTheTime(.lookingDownOften(episodes: 2), now: lateNight, upcomingEventCount: 0, lastLateNightSuggestionDate: nil, calendar: calendar) == .lateNightStop(sawTiredness: false))
        // Something still planned tonight → the normal nap offer.
        #expect(TrollCarePolicy.reasonConsideringTheTime(tired, now: lateNight, upcomingEventCount: 1, lastLateNightSuggestionDate: nil, calendar: calendar) == tired)
        // Afternoon → the normal nap offer.
        #expect(TrollCarePolicy.reasonConsideringTheTime(tired, now: afternoon, upcomingEventCount: 0, lastLateNightSuggestionDate: nil, calendar: calendar) == tired)
        // Already suggested 10 minutes ago → not again yet.
        #expect(TrollCarePolicy.reasonConsideringTheTime(tired, now: lateNight, upcomingEventCount: 0, lastLateNightSuggestionDate: lateNight.addingTimeInterval(-600), calendar: calendar) == tired)
        // 02:00 is still "late".
        #expect(TrollCarePolicy.isLateNight(calendar.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: 2))!, calendar: calendar))
    }

    @Test func dozingOffIsSaidRightAway() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        #expect(wellbeingCoach.ingest(sample(minute: 3, idleSeconds: 20, isFaceVisible: true, newDrowsinessLevels: [.microsleep])) == [.careReminderDue(.dozingOff(.microsleep))])
    }

    @Test func fallingAsleepDuringATaskIsSaidWhenPossibleNotDropped() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        // 15 s eyes closed while Troll speaks / asks (troll.log 2026-11-15, line 121): cannot say it yet.
        var busySample = sample(minute: 1, idleSeconds: 20, isFaceVisible: true, newDrowsinessLevels: [.microsleep], canInterruptNow: false)
        busySample.canInterruptForUrgentCheck = false
        #expect(wellbeingCoach.ingest(busySample).isEmpty)
        // 30 s later Troll is only working on a task: urgent checks may interrupt that.
        var workingSample = sample(minute: 1.5, idleSeconds: 50, isFaceVisible: true, canInterruptNow: false)
        workingSample.canInterruptForUrgentCheck = true
        #expect(wellbeingCoach.ingest(workingSample) == [.careReminderDue(.dozingOff(.microsleep))])
    }

    @Test func anUndeliveredDozingExpiresAfterTwoMinutes() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        var busySample = sample(minute: 1, idleSeconds: 20, isFaceVisible: true, newDrowsinessLevels: [.microsleep], canInterruptNow: false)
        busySample.canInterruptForUrgentCheck = false
        _ = wellbeingCoach.ingest(busySample)
        #expect(wellbeingCoach.ingest(sample(minute: 3.5, idleSeconds: 10, isFaceVisible: true)).isEmpty)
    }

    @Test func unansweredReminderCountsAsLaterAfterTwoMinutes() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0))
        #expect(wellbeingCoach.ingest(sample(minute: 30)).count == 1)
        #expect(wellbeingCoach.ingest(sample(minute: 33)).isEmpty)
        #expect(!wellbeingCoach.isWaitingForAnAnswer)
        #expect(wellbeingCoach.ignoredRemindersInARow == 1)
        // The real "no" arriving late is not counted a second time.
        wellbeingCoach.recordReminderAnswer(acceptedBreak: false, at: startDate.addingTimeInterval(34 * 60))
        #expect(wellbeingCoach.ignoredRemindersInARow == 1)
    }

    // MARK: - App time and meetings

    @Test func appTimeTrackerSumsVisitsAndEndsThemOnGaps() {
        var appTimeTracker = TrollAppTimeTracker()
        for second in stride(from: 0.0, through: 600, by: 5) {
            appTimeTracker.record(applicationName: "Code", windowTitle: "TrollAgent.swift — troll", at: startDate.addingTimeInterval(second))
        }
        for second in stride(from: 605.0, through: 785, by: 5) {
            appTimeTracker.record(applicationName: "Google Chrome", windowTitle: "Funny cats - YouTube", at: startDate.addingTimeInterval(second))
        }
        // Away for 10 minutes, then back in Code: a new visit, the gap is not counted.
        for second in stride(from: 1_400.0, through: 1_460, by: 5) {
            appTimeTracker.record(applicationName: "Code", windowTitle: "TrollAgent.swift — troll", at: startDate.addingTimeInterval(second))
        }
        let timeSpent = appTimeTracker.timeSpent(since: startDate, until: startDate.addingTimeInterval(2_000))
        #expect(timeSpent.count == 2)
        #expect(timeSpent.first?.applicationName == "Code")
        #expect(timeSpent.first?.seconds == 660)
        #expect(timeSpent.last?.distractionKeyword == "youtube")
        #expect(timeSpent.first?.distractionKeyword == nil)
    }

    @Test func meetingsAreRecognisedByAppOrWindowTitle() {
        #expect(TrollMeetingDetector.looksLikeMeeting(bundleIdentifier: "us.zoom.xos", windowTitle: ""))
        #expect(TrollMeetingDetector.looksLikeMeeting(bundleIdentifier: "com.google.Chrome", windowTitle: "Meet - abc-defg-hij"))
        #expect(!TrollMeetingDetector.looksLikeMeeting(bundleIdentifier: "com.google.Chrome", windowTitle: "Gmail"))
    }

    // MARK: - What Troll says

    @Test func spokenTextIsCleanedAndShortenedAtASentence() {
        #expect(TrollCareMessageWriter.cleanedSpokenText("  **\"Pak, istirahat?\"**  ") == "Pak, istirahat?")
        #expect(TrollCareMessageWriter.cleanedSpokenText("  \n ") == nil)
        let longText = String(repeating: "Sir, this is a sentence. ", count: 30)
        let shortenedText = TrollCareMessageWriter.cleanedSpokenText(longText)
        #expect((shortenedText?.count ?? 0) <= TrollCareMessageWriter.maximumSpokenCharacters)
        #expect(shortenedText?.hasSuffix(".") == true)
    }

    @Test func fallbackMessagesFollowTheLanguageAndNameTheMinutes() {
        let indonesianReminder = TrollCareMessageWriter.fallbackSpokenReminder(for: .sittingTooLong(minutes: 45), replyInIndonesian: true)
        #expect(indonesianReminder.contains("45 menit"))
        #expect(indonesianReminder.hasSuffix("?"))
        #expect(TrollCareMessageWriter.fallbackSpokenReminder(for: .lookingTired(eyeClosures: 3, yawns: 1), replyInIndonesian: false) == "Sir, your eyes keep closing and you're yawning. Are you tired? Want to sleep for 5 minutes? I'll wake you up.")
        #expect(TrollCareMessageWriter.fallbackSpokenReminder(for: .lateNightStop(sawTiredness: true), replyInIndonesian: true).contains("lanjutkan besok"))
        let workLines = TrollCareMessageWriter.recentWorkLines([
            TrollAppTimeTracker.TimeSpent(applicationName: "Code", windowTitle: "TrollAgent.swift", seconds: 1_080, distractionKeyword: nil),
            TrollAppTimeTracker.TimeSpent(applicationName: "Finder", windowTitle: "", seconds: 20, distractionKeyword: nil)
        ])
        #expect(workLines == ["- 18 min — Code: TrollAgent.swift"])
    }

    @Test func leftOffNoteFallsBackToTheMainNonDistractionWindow() {
        let leftOffNote = TrollCareMessageWriter.fallbackLeftOffNote(recentWork: [
            TrollAppTimeTracker.TimeSpent(applicationName: "Google Chrome", windowTitle: "Funny cats - YouTube", seconds: 900, distractionKeyword: "youtube"),
            TrollAppTimeTracker.TimeSpent(applicationName: "Code", windowTitle: "TrollAgent.swift", seconds: 600, distractionKeyword: nil)
        ], replyInIndonesian: false)
        #expect(leftOffNote == "You were in Code — TrollAgent.swift.")
        #expect(TrollCareMessageWriter.fallbackLeftOffNote(recentWork: [], replyInIndonesian: true) == nil)
    }

    // MARK: - Keyboard, mouse, window (TrackerMode formulas)

    @Test func activityScoresFollowTrackerMode() {
        #expect(TrollActivityScores.mouseScore(secondsSinceMouseInput: 10) == 100)
        #expect(TrollActivityScores.mouseScore(secondsSinceMouseInput: 35) == 30)
        #expect(TrollActivityScores.mouseScore(secondsSinceMouseInput: 80) == 0)
        #expect(TrollActivityScores.keyboardScore(secondsSinceKeyboardInput: 59) == 100)
        #expect(TrollActivityScores.keyboardScore(secondsSinceKeyboardInput: 60) == 0)
        #expect(TrollActivityScores.windowScore(distractionKeyword: "youtube") == 0)
        // Camera on: 0.4·80 + 0.2·100 + 0.2·100 + 0.2·0 = 72.
        #expect(TrollActivityScores.combinedFocusScore(cameraScore: 80, mouseScore: 100, keyboardScore: 100, windowScore: 0) == 72)
        // Camera off: 0.33·100 + 0.33·0 + 0.34·100 = 67.
        #expect(TrollActivityScores.combinedFocusScore(cameraScore: nil, mouseScore: 100, keyboardScore: 0, windowScore: 100) == 67)
    }

    // MARK: - Learning from answers

    private func historyEntry(daysAgo: Double, sittingMinutes: Int, acceptedBreak: Bool, limit: Int = 30) -> TrollCareHistoryEntry {
        TrollCareHistoryEntry(
            date: startDate.addingTimeInterval(-daysAgo * 24 * 60 * 60),
            reasonKind: "sitting",
            sittingMinutes: sittingMinutes,
            reminderLimitMinutes: limit,
            acceptedBreak: acceptedBreak
        )
    }

    @Test func trollLearnsToRemindWhenTheUserActuallyStops() {
        // Three days: "later" at 30, then "yes" at 41 / 40 / 43.
        let history = [
            historyEntry(daysAgo: 3, sittingMinutes: 30, acceptedBreak: false), historyEntry(daysAgo: 3, sittingMinutes: 41, acceptedBreak: true),
            historyEntry(daysAgo: 2, sittingMinutes: 31, acceptedBreak: false), historyEntry(daysAgo: 2, sittingMinutes: 40, acceptedBreak: true),
            historyEntry(daysAgo: 1, sittingMinutes: 30, acceptedBreak: false), historyEntry(daysAgo: 1, sittingMinutes: 43, acceptedBreak: true)
        ]
        #expect(TrollCareLearning.learnedSittingLimit(history: history, currentLimitMinutes: 30, now: startDate) == 40)
        // Already at 40: nothing to change.
        #expect(TrollCareLearning.learnedSittingLimit(history: history, currentLimitMinutes: 40, now: startDate) == nil)
    }

    @Test func trollKeepsTheTimingWhenTheUserSaysYes() {
        // Two of three first reminders accepted: the timing works, even though
        // on other days the user also took breaks at 45 minutes.
        let history = [
            historyEntry(daysAgo: 1, sittingMinutes: 30, acceptedBreak: true),
            historyEntry(daysAgo: 2, sittingMinutes: 30, acceptedBreak: true),
            historyEntry(daysAgo: 3, sittingMinutes: 30, acceptedBreak: false),
            historyEntry(daysAgo: 3, sittingMinutes: 45, acceptedBreak: true),
            historyEntry(daysAgo: 4, sittingMinutes: 45, acceptedBreak: true),
            historyEntry(daysAgo: 5, sittingMinutes: 45, acceptedBreak: true)
        ]
        #expect(TrollCareLearning.learnedSittingLimit(history: history, currentLimitMinutes: 30, now: startDate) == nil)
    }

    @Test func learningNeedsEnoughRecentEvidenceAndHasACeiling() {
        // Only two first reminders: too little to learn from.
        let thinHistory = [
            historyEntry(daysAgo: 1, sittingMinutes: 30, acceptedBreak: false), historyEntry(daysAgo: 1, sittingMinutes: 45, acceptedBreak: true),
            historyEntry(daysAgo: 2, sittingMinutes: 30, acceptedBreak: false), historyEntry(daysAgo: 2, sittingMinutes: 45, acceptedBreak: true)
        ]
        #expect(TrollCareLearning.learnedSittingLimit(history: thinHistory, currentLimitMinutes: 30, now: startDate) == nil)
        // Old evidence (10 days ago) does not count.
        let oldHistory = (0..<3).flatMap { _ in [historyEntry(daysAgo: 10, sittingMinutes: 30, acceptedBreak: false), historyEntry(daysAgo: 10, sittingMinutes: 45, acceptedBreak: true)] }
        #expect(TrollCareLearning.learnedSittingLimit(history: oldHistory, currentLimitMinutes: 30, now: startDate) == nil)
        // Never more than 50 minutes, even if the user only stops after 80.
        let longHistory = (1...3).flatMap { day in [historyEntry(daysAgo: Double(day), sittingMinutes: 30, acceptedBreak: false), historyEntry(daysAgo: Double(day), sittingMinutes: 80, acceptedBreak: true)] }
        #expect(TrollCareLearning.learnedSittingLimit(history: longHistory, currentLimitMinutes: 30, now: startDate) == 50)
    }

    @Test func reactionSummaryDescribesRecentAnswers() {
        let history = [
            historyEntry(daysAgo: 0, sittingMinutes: 30, acceptedBreak: false),
            historyEntry(daysAgo: 0, sittingMinutes: 42, acceptedBreak: true),
            historyEntry(daysAgo: 20, sittingMinutes: 30, acceptedBreak: true)
        ]
        let summary = TrollCareLearning.reactionSummary(history: history, now: startDate)
        #expect(summary?.contains("2 break questions, 1 answered yes") == true)
        #expect(summary?.contains("about 42 minutes") == true)
        #expect(summary?.contains("Today: 1 yes, 1 later/no") == true)
        #expect(TrollCareLearning.reactionSummary(history: [], now: startDate) == nil)
    }

    // MARK: - Dataset

    private func sampleFeatures() -> TrollCareFeatures {
        TrollCareFeatures(
            hourOfDay: 23, weekday: 1, isLateNight: true, sittingMinutes: 42, isOnBreak: false, isNapping: false,
            isCameraOn: true, isFaceVisible: true, eyesClosedShareLastMinute: 0.183, blinksPerMinute: 11,
            eyeClosuresLastTenMinutes: 2, yawnsLastTenMinutes: 1, headDownEpisodesLastFifteenMinutes: 0,
            headDownSecondsNow: 0, mouthOpenness: 0.052, cameraAttentionScore: 64, focusScore: 58,
            keyboardScore: 100, mouseScore: 40, windowScore: 100, secondsSinceKeyboard: 3, secondsSinceMouse: 33,
            distractionMinutesLastFortyFiveMinutes: 7, upcomingEventCount: 0
        )
    }

    @Test func datasetRowIsOneJSONLineThatReadsBackTheSame() {
        let checkRow = TrollCareDatasetRow(
            date: startDate, rowKind: "check", reasonKind: "tired", signKind: nil, answer: .noAnswer, features: sampleFeatures()
        )
        let jsonLine = TrollCareDataset.jsonLine(for: checkRow)
        #expect(jsonLine != nil)
        #expect(jsonLine?.contains("\n") == false)
        #expect(jsonLine?.contains("\"answer\":\"noAnswer\"") == true)
        #expect(jsonLine?.contains("\"schemaVersion\":5") == true)
        // Rows written before signSeconds existed (schema 1) still read back.
        let schemaOneLine = (jsonLine ?? "").replacingOccurrences(of: "\"schemaVersion\":5", with: "\"schemaVersion\":1")
        #expect(TrollCareDataset.row(fromJSONLine: schemaOneLine)?.answer == .noAnswer)
        #expect(TrollCareDataset.row(fromJSONLine: jsonLine ?? "") == checkRow)
    }

    @Test func datasetHoldsNoTextAboutTheUser() {
        // Only numbers and fixed labels: no window titles, app names or speech.
        let jsonLine = TrollCareDataset.jsonLine(for: TrollCareDatasetRow(
            date: startDate, rowKind: "periodic", reasonKind: nil, signKind: nil, answer: nil, features: sampleFeatures()
        )) ?? ""
        let featureNames = Set(Mirror(reflecting: sampleFeatures()).children.compactMap(\.label))
        #expect(!featureNames.contains { $0.lowercased().contains("title") || $0.lowercased().contains("name") || $0.lowercased().contains("text") })
        #expect(!jsonLine.contains("Code") && !jsonLine.contains("Chrome"))
    }

    @Test func periodicRowsAreFiveMinutesApartAndOnlyAtTheDesk() {
        #expect(TrollCareDataset.shouldWritePeriodicRow(lastPeriodicRowDate: nil, now: startDate, isUserAtTheDesk: true))
        #expect(!TrollCareDataset.shouldWritePeriodicRow(lastPeriodicRowDate: nil, now: startDate, isUserAtTheDesk: false))
        #expect(!TrollCareDataset.shouldWritePeriodicRow(lastPeriodicRowDate: startDate, now: startDate.addingTimeInterval(299), isUserAtTheDesk: true))
        #expect(TrollCareDataset.shouldWritePeriodicRow(lastPeriodicRowDate: startDate, now: startDate.addingTimeInterval(300), isUserAtTheDesk: true))
        #expect(TrollCareDataset.rounded(0.123456) == 0.123)
    }

    // MARK: - Answers must come after the question (troll.log 2026-11-15)

    @Test func aThankYouSaidBeforeTheQuestionIsNotAYes() {
        var answerGate = TrollQuestionAnswerGate()
        // Troll Care hands Gemini the question...
        answerGate.questionAsked()
        // ...the user, still replying to the reminder report, says "All right, thank you"...
        #expect(answerGate.userSpoke(at: startDate) == nil)
        // ...Gemini speaks the question and at once calls answer_permission(yes).
        answerGate.trollSpoke()
        #expect(answerGate.answerReceived(wasApproved: true, at: startDate.addingTimeInterval(8)) == .holdBack)
        #expect(answerGate.isQuestionOpen)
    }

    @Test func aReplyAfterTheQuestionIsAccepted() {
        var answerGate = TrollQuestionAnswerGate()
        answerGate.questionAsked()
        answerGate.trollSpoke()
        #expect(answerGate.userSpoke(at: startDate) == nil)
        #expect(answerGate.answerReceived(wasApproved: true, at: startDate.addingTimeInterval(1)) == .accept(wasApproved: true))
    }

    @Test func aLateTranscriptConfirmsAHeldBackAnswerOnlyWithinFourSeconds() {
        var answerGate = TrollQuestionAnswerGate()
        answerGate.questionAsked()
        answerGate.trollSpoke()
        #expect(answerGate.answerReceived(wasApproved: false, at: startDate) == .holdBack)
        // The user's "no" transcript arrives 1 s after the tool call → accepted.
        #expect(answerGate.userSpoke(at: startDate.addingTimeInterval(1)) == false)

        var slowGate = TrollQuestionAnswerGate()
        slowGate.questionAsked()
        slowGate.trollSpoke()
        #expect(slowGate.answerReceived(wasApproved: true, at: startDate) == .holdBack)
        // 6 s later is not a reply to that call.
        #expect(slowGate.userSpoke(at: startDate.addingTimeInterval(6)) == nil)
    }

    @Test func withNoOpenQuestionAnswersPassThrough() {
        var answerGate = TrollQuestionAnswerGate()
        #expect(answerGate.answerReceived(wasApproved: true, at: startDate) == .accept(wasApproved: true))
        answerGate.questionAsked()
        answerGate.questionClosed()
        #expect(!answerGate.isQuestionOpen)
    }

    // MARK: - HUD geometry and wellbeing assessment

    @Test func overlayPointsFollowAnAspectFillCamera() {
        // 16:9 picture in a 1600×900 view: one to one.
        let exactFit = TrollCameraOverlayGeometry.viewPoint(forNormalizedImagePoint: CGPoint(x: 0.25, y: 0.5), imageAspectRatio: 16.0 / 9.0, viewSize: CGSize(width: 1600, height: 900), isMirrored: false)
        #expect(exactFit == CGPoint(x: 400, y: 450))
        // Mirrored like a mirror: left becomes right.
        let mirrored = TrollCameraOverlayGeometry.viewPoint(forNormalizedImagePoint: CGPoint(x: 0.25, y: 0.5), imageAspectRatio: 16.0 / 9.0, viewSize: CGSize(width: 1600, height: 900), isMirrored: true)
        #expect(mirrored == CGPoint(x: 1200, y: 450))
        // A wider view (2000×900): the picture is 2000×1125, cropped top and bottom.
        let widerView = TrollCameraOverlayGeometry.viewPoint(forNormalizedImagePoint: CGPoint(x: 0.5, y: 0), imageAspectRatio: 16.0 / 9.0, viewSize: CGSize(width: 2000, height: 900), isMirrored: false)
        #expect(widerView == CGPoint(x: 1000, y: -112.5))
        // A 4:3 picture in a 16:9 view fills the width; a square view crops the sides.
        let squareView = TrollCameraOverlayGeometry.viewPoint(forNormalizedImagePoint: CGPoint(x: 0, y: 1), imageAspectRatio: 4.0 / 3.0, viewSize: CGSize(width: 900, height: 900), isMirrored: false)
        #expect(squareView == CGPoint(x: -150, y: 900))
        let faceRect = TrollCameraOverlayGeometry.viewRect(forNormalizedImageRect: CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.5), imageAspectRatio: 16.0 / 9.0, viewSize: CGSize(width: 1600, height: 900), isMirrored: true)
        #expect(faceRect == CGRect(x: 800, y: 225, width: 400, height: 450))
    }

    @Test func distanceIsEstimatedFromTheFaceSizeAndSortedIntoZones() {
        // Face box 45 % of the picture height ≈ 55 cm with the assumed face and lens.
        let estimated = TrollWellbeingAssessment.estimatedDistanceCentimeters(faceBoxHeightFraction: 0.45) ?? 0
        #expect(estimated > 52 && estimated < 58)
        func assess(_ faceBoxHeightFraction: Double) -> TrollWellbeingAssessment {
            TrollWellbeingAssessment.assess(isFaceVisible: true, faceBoxHeightFraction: faceBoxHeightFraction, headPose: .forward, headRollInRadians: 0, frameBrightness: 0.5)
        }
        #expect(assess(0.45).distanceLevel == .good)
        #expect(assess(0.45).distanceText == "Optimal · ≈55 cm")
        #expect(assess(0.80).distanceLevel == .critical)
        #expect(assess(0.80).postureText == "Leaning in")
        #expect(assess(0.20).distanceLevel == .warning)
        #expect(TrollWellbeingAssessment.estimatedDistanceCentimeters(faceBoxHeightFraction: 0) == nil)
    }

    @Test func postureAndLightComeFromHeadAngleAndBrightness() {
        func assess(headPose: TrollHeadPose = .forward, roll: Double = 0, brightness: Double? = 0.5, isFaceVisible: Bool = true) -> TrollWellbeingAssessment {
            TrollWellbeingAssessment.assess(isFaceVisible: isFaceVisible, faceBoxHeightFraction: 0.45, headPose: headPose, headRollInRadians: roll, frameBrightness: brightness)
        }
        #expect(assess().postureText == "Good")
        #expect(assess().postureLevel == .good)
        #expect(assess(headPose: .lookingDown).postureText == "Head down")
        #expect(assess(roll: 0.3).postureText == "Head tilted")
        #expect(assess(roll: -0.3).postureLevel == .warning)
        #expect(assess(brightness: 0.1).lightText == "Low")
        #expect(assess(brightness: 0.5).lightLevel == .good)
        #expect(assess(brightness: 0.9).lightText == "Very bright")
        #expect(assess(brightness: nil).lightLevel == .unknown)
        // No face: nothing is invented for posture or distance; light is still measured.
        let noFace = assess(brightness: 0.1, isFaceVisible: false)
        #expect(noFace.postureText == "—" && noFace.distanceText == "—" && noFace.lightText == "Low")
    }

    @Test func pausedBreakReminderStaysQuietButTiredChecksGoOn() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        wellbeingCoach.isSittingReminderPaused = true
        #expect(wellbeingCoach.nextSittingReminderDate() == nil)
        #expect(wellbeingCoach.ingest(sample(minute: 45, isFaceVisible: true)).isEmpty)
        // Tired signs are still asked about while paused.
        _ = wellbeingCoach.ingest(sample(minute: 46, isFaceVisible: true, newDrowsinessLevels: [.drowsy]))
        #expect(wellbeingCoach.ingest(sample(minute: 47, isFaceVisible: true, newDrowsinessLevels: [.drowsy])) == [.careReminderDue(.lookingTired(eyeClosures: 2, yawns: 0))])
        wellbeingCoach.finishCheck()
        wellbeingCoach.isSittingReminderPaused = false
        #expect(wellbeingCoach.ingest(sample(minute: 48, isFaceVisible: true)) == [.careReminderDue(.sittingTooLong(minutes: 48))])
    }

    @Test func countdownPointsAtTheLimitOrTheSnooze() {
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0))
        #expect(wellbeingCoach.nextSittingReminderDate() == startDate.addingTimeInterval(30 * 60))
        #expect(wellbeingCoach.sittingSeconds(at: startDate.addingTimeInterval(90)) == 90)
        _ = wellbeingCoach.ingest(sample(minute: 30))
        wellbeingCoach.recordReminderAnswer(acceptedBreak: false, at: startDate.addingTimeInterval(31 * 60))
        // After "later": the countdown runs to the snooze end (41 min).
        #expect(wellbeingCoach.nextSittingReminderDate() == startDate.addingTimeInterval(41 * 60))
    }

    @Test func focusTrendComparesTheLastFiveMinutesWithTheFiveBefore() {
        var scores: [(date: Date, score: Int)] = []
        // Minutes −10…−5: 50; minutes −5…0: 56 → +12 %.
        for secondsAgo in stride(from: 595.0, through: 305, by: -5) { scores.append((startDate.addingTimeInterval(-secondsAgo), 50)) }
        for secondsAgo in stride(from: 295.0, through: 0, by: -5) { scores.append((startDate.addingTimeInterval(-secondsAgo), 56)) }
        #expect(TrollFocusTrend.percentChange(scoresWithDates: scores, now: startDate) == 12)
        // Too little history (only 3 points in the earlier window): no number is shown.
        var thinHistory: [(date: Date, score: Int)] = []
        for secondsAgo in [400.0, 380, 360] { thinHistory.append((startDate.addingTimeInterval(-secondsAgo), 50)) }
        for secondsAgo in stride(from: 100.0, through: 0, by: -10) { thinHistory.append((startDate.addingTimeInterval(-secondsAgo), 56)) }
        #expect(TrollFocusTrend.percentChange(scoresWithDates: thinHistory, now: startDate) == nil)
    }

    // MARK: - Care scenarios (eye rest, too close, dim light, distracted)

    /// The camera sees the user at the desk; hands on the keyboard.
    private func scenarioSample(
        minute: Double,
        isFacingScreen: Bool = true,
        isTooClose: Bool = false,
        isLightLow: Bool = false,
        distractionSeconds: TimeInterval = 0,
        distractionKeywordInFront: String? = nil,
        newDrowsinessLevels: [TrollDrowsinessLevel] = [],
        canInterruptNow: Bool = true
    ) -> TrollWellbeingSample {
        var scenarioSample = sample(minute: minute, isFaceVisible: true, newDrowsinessLevels: newDrowsinessLevels, canInterruptNow: canInterruptNow)
        scenarioSample.isFacingScreen = isFacingScreen
        scenarioSample.isTooCloseToScreen = isTooClose
        scenarioSample.isLightLow = isLightLow
        scenarioSample.distractionSecondsInWindow = distractionSeconds
        scenarioSample.distractionKeywordInFront = distractionKeywordInFront
        return scenarioSample
    }

    /// One sample every 5 s (like the monitor) from `fromMinute` up to and
    /// including `throughMinute`; returns what happened and when.
    private func runCoach(
        _ wellbeingCoach: inout TrollWellbeingCoach,
        fromMinute: Double,
        throughMinute: Double,
        makeSample: (Double) -> TrollWellbeingSample
    ) -> [(minute: Double, event: TrollWellbeingEvent)] {
        var happened: [(minute: Double, event: TrollWellbeingEvent)] = []
        let firstStep = Int((fromMinute * 12).rounded())
        let lastStep = Int((throughMinute * 12).rounded())
        guard firstStep <= lastStep else { return happened }
        for step in firstStep...lastStep {
            let minute = Double(step) / 12
            for wellbeingEvent in wellbeingCoach.ingest(makeSample(minute)) {
                happened.append((minute, wellbeingEvent))
            }
        }
        return happened
    }

    private func coachWithout(_ disabledScenarios: Set<TrollCareScenario>) -> TrollWellbeingCoach {
        var wellbeingSettings = TrollWellbeingSettings()
        wellbeingSettings.disabledScenarios = disabledScenarios
        return TrollWellbeingCoach(settings: wellbeingSettings)
    }

    @Test func eyeRestIsShownSilentlyFirstAndSaidOnlyIfNothingChanges() {
        var wellbeingCoach = coachWithout([.sittingBreak])
        // 20 minutes on the screen: a silent notice in the pill — no voice.
        let firstTwentyMinutes = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 21) { scenarioSample(minute: $0) }
        #expect(firstTwentyMinutes.count == 1)
        #expect(firstTwentyMinutes.first?.minute == 20)
        #expect(firstTwentyMinutes.first?.event == .careNoticeDue(.eyeRest))
        // The user keeps staring: two minutes later Troll says it, and the next 20 minutes start.
        let afterTheNotice = runCoach(&wellbeingCoach, fromMinute: 21 + 1.0 / 12, throughMinute: 45) { scenarioSample(minute: $0) }
        #expect(afterTheNotice.map(\.event) == [.careNudgeDue(.eyeRest), .careNoticeDue(.eyeRest), .careNudgeDue(.eyeRest)])
        #expect(afterTheNotice.first?.minute == 22)
        #expect(wellbeingCoach.screenGazeMinutes(at: startDate.addingTimeInterval(45 * 60)) < 3)
    }

    @Test func aNoticeThatIsFollowedIsNeverSaidOutLoud() {
        var wellbeingCoach = coachWithout([.sittingBreak])
        // Notice at 20:00; from 20:30 the user looks away for 40 seconds.
        let happened = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 30) { minute in
            scenarioSample(minute: minute, isFacingScreen: !(minute >= 20.5 && minute < 20.5 + 40.0 / 60))
        }
        #expect(happened.map(\.event) == [.careNoticeDue(.eyeRest), .careNoticeHeeded(.eyeRest)])
        #expect(happened.last.map { $0.minute > 20.5 && $0.minute < 21.2 } == true)
    }

    @Test func aLongLookAwayRestartsEyeRestButAGlanceDoesNot() {
        // A 10-second glance away at minute 10: the notice still comes at 20.
        var glancingCoach = coachWithout([.sittingBreak])
        let withGlance = runCoach(&glancingCoach, fromMinute: 0, throughMinute: 21) { minute in
            scenarioSample(minute: minute, isFacingScreen: !(minute >= 10 && minute < 10 + 10.0 / 60))
        }
        #expect(withGlance.first?.event == .careNoticeDue(.eyeRest))
        #expect(withGlance.first?.minute == 20)

        // 30 seconds looking away at minute 10 rests the eyes: counted anew from 10:30.
        var restingCoach = coachWithout([.sittingBreak])
        let withRest = runCoach(&restingCoach, fromMinute: 0, throughMinute: 31) { minute in
            scenarioSample(minute: minute, isFacingScreen: !(minute >= 10 && minute < 10.5))
        }
        #expect(withRest.map(\.event) == [.careNoticeDue(.eyeRest)])
        #expect(withRest.first?.minute == 30.5)
    }

    @Test func eyeRestIsLeftOutWhenTheBreakQuestionIsNear() {
        var wellbeingSettings = TrollWellbeingSettings()
        wellbeingSettings.sittingLimitMinutes = 22
        var wellbeingCoach = TrollWellbeingCoach(settings: wellbeingSettings)
        let happened = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 22) { scenarioSample(minute: $0) }
        // At 20 min the break question is 2 minutes away: no "look away" first.
        #expect(happened.count == 1)
        #expect(happened.first?.event == .careReminderDue(.sittingTooLong(minutes: 22)))
    }

    @Test func tooCloseIsNoticedSaidAndThenQuietForTwentyMinutes() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        // Too close from minute 1, with a 10-second flicker above the limit at 1:30.
        let happened = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 28) { minute in
            let isFlicker = minute >= 1.5 && minute < 1.5 + 10.0 / 60
            return scenarioSample(minute: minute, isTooClose: minute >= 1 && !isFlicker)
        }
        #expect(happened.map(\.event) == [
            .careNoticeDue(.tooCloseToScreen), .careNudgeDue(.tooCloseToScreen),
            .careNoticeDue(.tooCloseToScreen), .careNudgeDue(.tooCloseToScreen)
        ])
        #expect(happened.map(\.minute) == [3, 5, 25, 27])
        // Not too close for 30 s: counted anew.
        var movingCoach = coachWithout([.sittingBreak, .eyeRest])
        let whenLeaningBack = runCoach(&movingCoach, fromMinute: 0, throughMinute: 4) { minute in
            scenarioSample(minute: minute, isTooClose: minute < 1.5 || minute >= 2)
        }
        #expect(whenLeaningBack.map(\.event) == [.careNoticeDue(.tooCloseToScreen)])
        #expect(whenLeaningBack.first?.minute == 4)
    }

    @Test func dimLightIsMentionedOnceInTwoHours() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        let happened = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 135) { scenarioSample(minute: $0, isLightLow: true) }
        #expect(happened.map(\.event) == [.careNoticeDue(.dimLight), .careNudgeDue(.dimLight), .careNoticeDue(.dimLight), .careNudgeDue(.dimLight)])
        #expect(happened.map(\.minute) == [10, 12, 132, 134])
    }

    @Test func gentleRemindersKeepTenMinutesApart() {
        var wellbeingCoach = coachWithout([.sittingBreak])
        // Dark from the start, leaning in from 8:30, eyes on the screen all along — and nothing changes.
        let happened = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 37) { minute in
            scenarioSample(minute: minute, isTooClose: minute >= 8.5, isLightLow: true)
        }
        #expect(happened.map(\.event) == [
            .careNoticeDue(.dimLight), .careNudgeDue(.dimLight),
            .careNoticeDue(.tooCloseToScreen), .careNudgeDue(.tooCloseToScreen),
            .careNoticeDue(.eyeRest), .careNudgeDue(.eyeRest)
        ])
        #expect(happened.map(\.minute) == [10, 12, 22, 24, 34, 36])
    }

    @Test func gentleRemindersStayQuietAfterAQuestionAndWhileTrollMayNotSpeak() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        // Too close from minute 1 (due at 3) — but at minute 3 Troll asks "are you tired?".
        let happened = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 9) { minute in
            let drowsinessLevels: [TrollDrowsinessLevel] = (minute == 2 || minute == 3) ? [.drowsy] : []
            return scenarioSample(minute: minute, isTooClose: minute >= 1, newDrowsinessLevels: drowsinessLevels)
        }
        #expect(happened.first?.event == .careReminderDue(.lookingTired(eyeClosures: 2, yawns: 0)))
        #expect(happened.first?.minute == 3)
        // The question is open for 2 minutes (no answer), then 5 quiet minutes after it was asked.
        #expect(happened.count == 2)
        #expect(happened.last?.event == .careNoticeDue(.tooCloseToScreen))
        #expect(happened.last?.minute == 8)

        // While Troll may not interrupt, nothing is shown; it comes when Troll is free.
        var busyCoach = coachWithout([.sittingBreak])
        let whileBusy = runCoach(&busyCoach, fromMinute: 0, throughMinute: 26) { minute in
            scenarioSample(minute: minute, canInterruptNow: minute >= 25)
        }
        #expect(whileBusy.map(\.event) == [.careNoticeDue(.eyeRest)])
        #expect(whileBusy.first?.minute == 25)
    }

    /// How much Troll talks: one hour at the screen, every question answered
    /// "later" after 10 seconds, every silent notice ignored. Five things
    /// said out loud, never two within 5 minutes; the rest is silent.
    @Test func anHourOfIgnoringEverythingIsFiveSpokenSentences() {
        var wellbeingCoach = TrollWellbeingCoach()
        var happened: [(minute: Double, event: TrollWellbeingEvent)] = []
        for step in 0...(60 * 12) {
            let minute = Double(step) / 12
            for wellbeingEvent in wellbeingCoach.ingest(scenarioSample(minute: minute)) {
                happened.append((minute, wellbeingEvent))
                if case .careReminderDue = wellbeingEvent {
                    wellbeingCoach.recordReminderAnswer(acceptedBreak: false, at: startDate.addingTimeInterval(minute * 60 + 10))
                }
            }
        }
        let spoken = happened.filter { happenedEvent in
            if case .careNoticeDue = happenedEvent.event { return false }
            if case .careNoticeHeeded = happenedEvent.event { return false }
            return true
        }
        #expect(spoken.map(\.event) == [
            .careNudgeDue(.eyeRest),
            .careReminderDue(.sittingTooLong(minutes: 30)),
            .careReminderDue(.sittingTooLong(minutes: 40)),
            .careReminderDue(.sittingTooLong(minutes: 50)),
            .careNudgeDue(.eyeRest)
        ])
        let secondsBetweenSpoken = zip(spoken, spoken.dropFirst()).map { ($1.minute - $0.minute) * 60 }
        #expect((secondsBetweenSpoken.min() ?? 0) >= 299)
        // The silent notices: three of them, each before anything was said about it.
        #expect(happened.filter { $0.event == .careNoticeDue(.eyeRest) }.count == 3)
        #expect(wellbeingCoach.isQuietAboutBreaks)
    }

    @Test func distractedIsAskedAfterTenOfFifteenMinutesWhileStillThere() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = wellbeingCoach.ingest(scenarioSample(minute: 0))
        // 9 minutes of YouTube: not yet.
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 12, distractionSeconds: 540, distractionKeywordInFront: "youtube")).isEmpty)
        // 10 minutes, but already back at work: not asked.
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 13, distractionSeconds: 600, distractionKeywordInFront: nil)).isEmpty)
        // 10 minutes and still there → "back to work?"
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 14, distractionSeconds: 610, distractionKeywordInFront: "youtube"))
            == [.careReminderDue(.distracted(minutes: 10, ofLastMinutes: 15, keyword: "youtube"))])
        wellbeingCoach.finishCheck()
        // Not again for 30 minutes…
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 20, distractionSeconds: 900, distractionKeywordInFront: "youtube")).isEmpty)
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 43.9, distractionSeconds: 900, distractionKeywordInFront: "youtube")).isEmpty)
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 44, distractionSeconds: 900, distractionKeywordInFront: "youtube"))
            == [.careReminderDue(.distracted(minutes: 15, ofLastMinutes: 15, keyword: "youtube"))])
        wellbeingCoach.finishCheck()
        // …and after "no, I'm resting": an hour of silence about it.
        wellbeingCoach.muteDistractionChecks(at: startDate.addingTimeInterval(44 * 60))
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 75, distractionSeconds: 900, distractionKeywordInFront: "netflix")).isEmpty)
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 103.9, distractionSeconds: 900, distractionKeywordInFront: "netflix")).isEmpty)
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 104, distractionSeconds: 900, distractionKeywordInFront: "netflix"))
            == [.careReminderDue(.distracted(minutes: 15, ofLastMinutes: 15, keyword: "netflix"))])
    }

    @Test func switchedOffScenariosNeverSpeak() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest, .tooClose, .dimLight, .distracted, .tired, .phone])
        let happened = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 45) { minute in
            var everythingAtOnce = scenarioSample(
                minute: minute,
                isTooClose: true,
                isLightLow: true,
                distractionSeconds: 900,
                distractionKeywordInFront: "youtube",
                newDrowsinessLevels: (minute == 5 || minute == 6) ? [.drowsy] : []
            )
            if minute == 8 || minute == 12 {
                everythingAtOnce = sample(minute: minute, idleSeconds: 25, isFaceVisible: true)
                everythingAtOnce.lookingDownSeconds = 20
            }
            return everythingAtOnce
        }
        #expect(happened.isEmpty)
        #expect(wellbeingCoach.nextSittingReminderDate() == nil)
        // Switched on again, the same morning speaks up at once.
        wellbeingCoach.settings.disabledScenarios = [.sittingBreak, .eyeRest, .dimLight, .distracted, .tired, .phone]
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 45.1, isTooClose: true)) == [.careNoticeDue(.tooCloseToScreen)])
    }

    @Test func lateAtNightDistractionBecomesContinueTomorrow() {
        var lateNightComponents = DateComponents()
        lateNightComponents.year = 2026; lateNightComponents.month = 11; lateNightComponents.day = 16; lateNightComponents.hour = 23
        let lateNight = Calendar.current.date(from: lateNightComponents)!
        let distracted = TrollCareReason.distracted(minutes: 10, ofLastMinutes: 15, keyword: "youtube")
        #expect(TrollCarePolicy.reasonConsideringTheTime(distracted, now: lateNight, upcomingEventCount: 0, lastLateNightSuggestionDate: nil) == .lateNightStop(sawTiredness: false))
        #expect(TrollCarePolicy.reasonConsideringTheTime(distracted, now: lateNight, upcomingEventCount: 1, lastLateNightSuggestionDate: nil) == distracted)
        #expect(TrollCareHistoryEntry.reasonKind(for: distracted) == "distracted")
    }

    @Test func sustainedConditionForgivesShortGapsOnly() {
        var sustainedCondition = TrollSustainedCondition()
        #expect(sustainedCondition.update(isTrue: true, at: startDate, forgivenGapSeconds: 15) == 0)
        #expect(sustainedCondition.update(isTrue: true, at: startDate.addingTimeInterval(30), forgivenGapSeconds: 60) == 30)
        // False for 10 s: still holding.
        #expect(sustainedCondition.update(isTrue: false, at: startDate.addingTimeInterval(40), forgivenGapSeconds: 15) == 40)
        #expect(sustainedCondition.update(isTrue: true, at: startDate.addingTimeInterval(45), forgivenGapSeconds: 15) == 45)
        // False for 20 s: over.
        #expect(sustainedCondition.update(isTrue: false, at: startDate.addingTimeInterval(65), forgivenGapSeconds: 15) == 0)
        #expect(sustainedCondition.heldSince == nil)
        // Nothing sampled for an hour (Mac asleep): it does not count as held all that time.
        _ = sustainedCondition.update(isTrue: true, at: startDate.addingTimeInterval(100), forgivenGapSeconds: 15)
        #expect(sustainedCondition.update(isTrue: true, at: startDate.addingTimeInterval(3700), forgivenGapSeconds: 15) == 0)
    }

    @Test func scenarioTallyCountsTodayAndStartsFreshTomorrow() {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        var scenarioTally = TrollCareScenarioTally()
        #expect(scenarioTally.count(for: .eyeRest, at: startDate, calendar: utcCalendar) == 0)
        scenarioTally.record(.eyeRest, at: startDate, calendar: utcCalendar)
        scenarioTally.record(.eyeRest, at: startDate.addingTimeInterval(1200), calendar: utcCalendar)
        scenarioTally.record(.phone, at: startDate.addingTimeInterval(1300), calendar: utcCalendar)
        #expect(scenarioTally.count(for: .eyeRest, at: startDate.addingTimeInterval(1400), calendar: utcCalendar) == 2)
        #expect(scenarioTally.count(for: .phone, at: startDate.addingTimeInterval(1400), calendar: utcCalendar) == 1)
        #expect(scenarioTally.lastDate(for: .eyeRest, at: startDate.addingTimeInterval(1400), calendar: utcCalendar) == startDate.addingTimeInterval(1200))
        // Saved and read back unchanged.
        let tallyEncoder = JSONEncoder(); tallyEncoder.dateEncodingStrategy = .iso8601
        let tallyDecoder = JSONDecoder(); tallyDecoder.dateDecodingStrategy = .iso8601
        let savedTallyData = (try? tallyEncoder.encode(scenarioTally)) ?? Data()
        #expect((try? tallyDecoder.decode(TrollCareScenarioTally.self, from: savedTallyData)) == scenarioTally)
        // The next day: yesterday's numbers are not shown, and counting starts at one.
        let nextDay = startDate.addingTimeInterval(24 * 60 * 60)
        #expect(scenarioTally.count(for: .eyeRest, at: nextDay, calendar: utcCalendar) == 0)
        #expect(scenarioTally.lastDate(for: .eyeRest, at: nextDay, calendar: utcCalendar) == nil)
        scenarioTally.record(.eyeRest, at: nextDay, calendar: utcCalendar)
        #expect(scenarioTally.count(for: .eyeRest, at: nextDay, calendar: utcCalendar) == 1)
        #expect(scenarioTally.count(for: .phone, at: nextDay, calendar: utcCalendar) == 0)
    }

    @Test func everyScenarioHasARuleASentenceAndARehearsal() {
        var wellbeingSettings = TrollWellbeingSettings()
        wellbeingSettings.eyeRestMinutes = 25
        wellbeingSettings.sittingLimitMinutes = 35
        wellbeingSettings.distractionMinutesBeforeCheck = 7
        #expect(TrollCareScenario.allCases.count == 13)
        for careScenario in TrollCareScenario.allCases {
            #expect(!careScenario.title.isEmpty)
            #expect(careScenario.ruleText(settings: wellbeingSettings, napMinutes: 5).contains("→"))
            switch TrollCareRehearsal.rehearsal(for: careScenario, settings: wellbeingSettings) {
            case .question(let careReason):
                #expect(careScenario.kind == .question)
                #expect(TrollCareScenario.scenario(for: careReason) == careScenario)
                // (The nap offers end with "I'll wake you up." after their question.)
                #expect(TrollCareMessageWriter.fallbackSpokenReminder(for: careReason, replyInIndonesian: false).contains("?"))
                #expect(TrollCareMessageWriter.fallbackSpokenReminder(for: careReason, replyInIndonesian: true).contains("?"))
            case .nudge(let careNudge):
                #expect(careScenario.kind == .nudge)
                #expect(careNudge.scenario == careScenario)
            case .greeting:
                #expect(careScenario.kind == .greeting)
            }
        }
        // The rule text follows the settings, so it cannot disagree with the rule.
        #expect(TrollCareScenario.eyeRest.ruleText(settings: wellbeingSettings, napMinutes: 5).hasPrefix("25 min"))
        #expect(TrollCareScenario.sittingBreak.ruleText(settings: wellbeingSettings, napMinutes: 5).contains("35 min"))
        #expect(TrollCareScenario.distracted.ruleText(settings: wellbeingSettings, napMinutes: 5).hasPrefix("7 of the last 15 min"))
        #expect(TrollCareScenario.tired.ruleText(settings: wellbeingSettings, napMinutes: 8).contains("8-min nap"))
        // The gentle sentences: both languages, with the numbers of the settings, never a question.
        for careNudge in TrollCareNudge.allCases {
            let englishSentence = TrollCareMessageWriter.nudgeSentence(for: careNudge, replyInIndonesian: false, settings: wellbeingSettings)
            let indonesianSentence = TrollCareMessageWriter.nudgeSentence(for: careNudge, replyInIndonesian: true, settings: wellbeingSettings)
            #expect(englishSentence.hasPrefix("Sir,") && indonesianSentence.hasPrefix("Pak,"))
            #expect(!englishSentence.contains("?") && !indonesianSentence.contains("?"))
        }
        #expect(TrollCareMessageWriter.nudgeSentence(for: .eyeRest, replyInIndonesian: false, settings: wellbeingSettings).contains("25 minutes"))
        let distractedQuestion = TrollCareMessageWriter.fallbackSpokenReminder(for: .distracted(minutes: 11, ofLastMinutes: 15, keyword: "youtube"), replyInIndonesian: false)
        #expect(distractedQuestion.contains("11 of the last 15 minutes") && distractedQuestion.contains("Youtube"))
    }

    @Test func greetingComesAfterHalfAMinuteAwayAndSaysHowLong() {
        let wellbeingSettings = TrollWellbeingSettings()
        // The user stepped away about half a minute (measured 55 s) and expected a greeting.
        #expect(wellbeingSettings.awaySecondsBeforeWelcomeBack <= 30)
        #expect(TrollCareScenario.welcomeBack.ruleText(settings: wellbeingSettings, napMinutes: 5).hasPrefix("Away over 30 s →"))
        var longerSettings = wellbeingSettings
        longerSettings.awaySecondsBeforeWelcomeBack = 120
        #expect(TrollCareScenario.welcomeBack.ruleText(settings: longerSettings, napMinutes: 5).hasPrefix("Away over 2 min →"))
        #expect(TrollCareMessageWriter.welcomeBackAfterSteppingAwaySentence(awaySeconds: 32, leftOffNote: nil, replyInIndonesian: false) == "Welcome back, sir. You were away about half a minute.")
        #expect(TrollCareMessageWriter.welcomeBackAfterSteppingAwaySentence(awaySeconds: 32, leftOffNote: nil, replyInIndonesian: true) == "Selamat datang kembali, Pak. Tadi pergi sekitar setengah menit.")
        #expect(TrollCareMessageWriter.welcomeBackAfterSteppingAwaySentence(awaySeconds: 55, leftOffNote: nil, replyInIndonesian: false) == "Welcome back, sir. You were away about a minute.")
    }

    @Test func aConversationThatOnlyWaitsDoesNotSilenceTrollCare() {
        func isOnlyWaiting(secondsSinceLastSpeech: TimeInterval = 40, heardWords: Bool = false, trollBusy: Bool = false, openQuestion: Bool = false, activeTask: Bool = false) -> Bool {
            TrollCareSpeakingPolicy.isConversationOnlyWaiting(
                secondsSinceLastSpeech: secondsSinceLastSpeech,
                quietSecondsNeeded: 15,
                hasHeardWordsInThisTurn: heardWords,
                isTrollSpeakingOrThinking: trollBusy,
                hasOpenQuestion: openQuestion,
                hasActiveTask: activeTask
            )
        }
        // "Hi Troll", then silence while the user is away: Troll Care may speak.
        #expect(isOnlyWaiting())
        // A real exchange is never cut into.
        #expect(!isOnlyWaiting(secondsSinceLastSpeech: 6))
        #expect(!isOnlyWaiting(heardWords: true))
        #expect(!isOnlyWaiting(trollBusy: true))
        #expect(!isOnlyWaiting(openQuestion: true))
        #expect(!isOnlyWaiting(activeTask: true))
    }

    @Test func pillNoticesAreShortAndInBothLanguages() {
        for careNudge in TrollCareNudge.allCases {
            let englishNotice = TrollCareMessageWriter.pillNotice(for: careNudge, replyInIndonesian: false)
            let indonesianNotice = TrollCareMessageWriter.pillNotice(for: careNudge, replyInIndonesian: true)
            #expect(!englishNotice.isEmpty && englishNotice != indonesianNotice)
            // One line of the pill (340 pt wide, 11 pt text) holds about 40 characters.
            #expect(englishNotice.count <= 40 && indonesianNotice.count <= 40)
        }
        #expect(TrollCareMessageWriter.welcomeBackPillNotice(replyInIndonesian: false) == "Welcome back")
    }

    @Test func assessmentFlagsTooCloseAndLowLightForTheScenarios() {
        // A face filling 70 % of the picture height is about 35 cm away.
        let leaningIn = TrollWellbeingAssessment.assess(isFaceVisible: true, faceBoxHeightFraction: 0.70, headPose: .forward, headRollInRadians: 0, frameBrightness: 0.5)
        #expect(leaningIn.isTooClose && !leaningIn.isLightLow)
        let inTheDark = TrollWellbeingAssessment.assess(isFaceVisible: true, faceBoxHeightFraction: 0.45, headPose: .forward, headRollInRadians: 0, frameBrightness: 0.10)
        #expect(!inTheDark.isTooClose && inTheDark.isLightLow)
        let nobodyInTheDark = TrollWellbeingAssessment.assess(isFaceVisible: false, faceBoxHeightFraction: nil, headPose: .unknown, headRollInRadians: nil, frameBrightness: 0.10)
        #expect(!nobodyInTheDark.isTooClose && nobodyInTheDark.isLightLow)
        #expect(!TrollWellbeingAssessment.unknown.isTooClose && !TrollWellbeingAssessment.unknown.isLightLow)
    }

    // MARK: - Care log and glossary (what an AI reads)

    @Test func careLogLineIsOneTaggedLineWithNumbers() {
        let jakartaPlusOne = TimeZone(secondsFromGMT: 8 * 3600)!
        let logLine = TrollCareLogFormat.line(
            date: startDate,
            tag: .eyeClosureEnded,
            text: "Eyes were closed 4.9 s in total\n(eyes open | again)",
            values: [("seconds", "4.9"), ("level", "deep sleep"), ("focus", "95")],
            timeZone: jakartaPlusOne
        )
        // Time, tag, a sentence for people, then key=value — always on ONE line.
        #expect(logLine == "2027-01-15T16:00:00+08:00 [care:eye_closure_ended] Eyes were closed 4.9 s in total (eyes open / again) | seconds=4.9 level=deep_sleep focus=95")
        #expect(TrollCareLogFormat.line(date: startDate, tag: .yawn, text: "Yawn", values: [], timeZone: jakartaPlusOne) == "2027-01-15T16:00:00+08:00 [care:yawn] Yawn")
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        #expect(TrollCareLogFormat.fileName(for: startDate, calendar: utcCalendar) == "care-log-2027-01-15.txt")
        // Tags are stable machine words, each one different.
        let tagNames = TrollCareLogTag.allCases.map(\.rawValue)
        #expect(Set(tagNames).count == tagNames.count)
        #expect(tagNames.allSatisfy { tagName in !tagName.isEmpty && tagName.allSatisfy { $0 == "_" || ($0 >= "a" && $0 <= "z") } })
    }

    @Test func glossaryIsWrittenFromTheRulesThemselves() {
        var wellbeingSettings = TrollWellbeingSettings()
        wellbeingSettings.eyeRestMinutes = 25
        wellbeingSettings.minutesBetweenNudges = 12
        wellbeingSettings.disabledScenarios = [.dimLight]
        let glossary = TrollCareGlossary.text(settings: wellbeingSettings, napMinutes: 7)
        // The numbers are the constants the rules use.
        #expect(glossary.contains("below \(Int(TrollAttentionAnalyzer.closedShareOfOpenEyeLevel * 100)) % of this user's own open-eye level"))
        #expect(glossary.contains("over 3 s = drowsy, over 15 s = microsleep, over 60 s = deep sleep"))
        #expect(glossary.contains("at least 0.45 for 2 s"))
        #expect(glossary.contains("under 40 cm = too close"))
        #expect(glossary.contains("never closer than 12 min"))
        // The weights in the text are the weights of the score.
        #expect(glossary.contains("40 % camera + 20 % mouse + 20 % keyboard + 20 % window"))
        #expect(TrollActivityScores.combinedFocusScore(cameraScore: 100, mouseScore: 0, keyboardScore: 0, windowScore: 0) == 40)
        #expect(TrollActivityScores.combinedFocusScore(cameraScore: 0, mouseScore: 100, keyboardScore: 0, windowScore: 0) == 20)
        #expect(glossary.contains("33 % mouse + 33 % keyboard + 34 % window"))
        #expect(TrollActivityScores.combinedFocusScore(cameraScore: nil, mouseScore: 0, keyboardScore: 0, windowScore: 100) == 34)
        // The attention points in the text are the points of the score.
        #expect(glossary.contains("40 + eyes open 15 (closed −15) + gaze centre 20 (to a side 5) + head forward 20 (turned aside 5, looking down −10) + face centred 10"))
        #expect(TrollAttentionAnalyzer.attentionScore(areEyesOpen: false, gazeDirection: .unknown, headPose: .unknown, isFaceCentered: false, blinksPerMinute: 30) == 25)
        #expect(TrollAttentionAnalyzer.attentionScore(areEyesOpen: true, gazeDirection: .left, headPose: .lookingDown, isFaceCentered: false, blinksPerMinute: 30) == 50)
        // Every scenario with its current rule, every log tag with its meaning.
        for careScenario in TrollCareScenario.allCases {
            #expect(glossary.contains("- \(careScenario.title) (\(careScenario.kind.rawValue))"))
            #expect(glossary.contains(careScenario.ruleText(settings: wellbeingSettings, napMinutes: 7)))
        }
        #expect(glossary.contains("- Dim light (nudge) [switched off]:"))
        #expect(glossary.contains("25 min on the screen"))
        for careLogTag in TrollCareLogTag.allCases {
            #expect(glossary.contains("- \(careLogTag.rawValue): \(careLogTag.meaning)"))
        }
    }

    // MARK: - Patterns: when to speak (TrollCarePatterns.swift)

    /// At the desk, eyes on the screen, in the middle of work.
    private func focusedSample(minute: Double, isInDeepFocus: Bool = true, isTypingNow: Bool = true, isAtBreakpoint: Bool = false) -> TrollWellbeingSample {
        var focusedSample = scenarioSample(minute: minute)
        focusedSample.isInDeepFocus = isInDeepFocus
        focusedSample.isTypingNow = isTypingNow
        focusedSample.isAtBreakpoint = isAtBreakpoint
        return focusedSample
    }

    @Test func breakQuestionWaitsForABreakpointDuringDeepFocus() {
        // Deep focus all along; the user pauses at minute 36.
        var wellbeingCoach = coachWithout([.eyeRest])
        let withAPause = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 37) { minute in
            focusedSample(minute: minute, isAtBreakpoint: minute == 36)
        }
        #expect(withAPause.map(\.event) == [.careReminderDue(.sittingTooLong(minutes: 36))])
        #expect(withAPause.first?.minute == 36)

        // No pause at all: asked anyway after 10 minutes of waiting.
        var neverPausingCoach = coachWithout([.eyeRest])
        let withoutAPause = runCoach(&neverPausingCoach, fromMinute: 0, throughMinute: 41) { focusedSample(minute: $0) }
        #expect(withoutAPause.map(\.event) == [.careReminderDue(.sittingTooLong(minutes: 40))])

        // Only typing (not yet deep focus): the wait is one minute.
        var typingCoach = coachWithout([.eyeRest])
        let whileTyping = runCoach(&typingCoach, fromMinute: 0, throughMinute: 32) { focusedSample(minute: $0, isInDeepFocus: false) }
        #expect(whileTyping.map(\.event) == [.careReminderDue(.sittingTooLong(minutes: 31))])

        // Not in the middle of anything: at once, as before.
        var idleCoach = coachWithout([.eyeRest])
        let whenFree = runCoach(&idleCoach, fromMinute: 0, throughMinute: 31) { focusedSample(minute: $0, isInDeepFocus: false, isTypingNow: false) }
        #expect(whenFree.first?.minute == 30)
    }

    @Test func gentleNoticeWaitsForABreakpointButFallingAsleepNeverDoes() {
        var wellbeingCoach = coachWithout([.sittingBreak])
        let happened = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 24) { minute in
            focusedSample(minute: minute, isAtBreakpoint: minute == 23)
        }
        // Eye rest was due at 20; it appears at the pause at 23.
        #expect(happened.map(\.event) == [.careNoticeDue(.eyeRest)])
        #expect(happened.first?.minute == 23)

        var sleepyCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = sleepyCoach.ingest(focusedSample(minute: 0))
        var fellAsleepSample = focusedSample(minute: 3)
        fellAsleepSample = TrollWellbeingSample(
            date: fellAsleepSample.date, secondsSinceLastKeyboardOrMouseInput: 20, isScreenLocked: false,
            isFaceVisible: true, newDrowsinessLevels: [.microsleep], canInterruptNow: true
        )
        fellAsleepSample.isInDeepFocus = true
        fellAsleepSample.isTypingNow = true
        #expect(sleepyCoach.ingest(fellAsleepSample) == [.careReminderDue(.dozingOff(.microsleep))])
    }

    @Test func deepFocusIsFiveMinutesInOneAppWithBusyHands() {
        var deepFocusDetector = TrollDeepFocusDetector()
        func update(second: Double, app: String? = "Code", idle: TimeInterval = 2, distraction: Bool = false) -> Bool {
            deepFocusDetector.update(date: startDate.addingTimeInterval(second), frontApplicationName: app, idleSeconds: idle, isDistractionInFront: distraction)
        }
        for second in stride(from: 0.0, to: 300, by: 5) { #expect(!update(second: second)) }
        #expect(update(second: 300))
        // Another app: the stretch starts again.
        #expect(!update(second: 305, app: "Safari"))
        for second in stride(from: 310.0, to: 605, by: 5) { _ = update(second: second, app: "Safari") }
        #expect(update(second: 605, app: "Safari"))
        // A 40-second pause ends it; so does a distraction window; so does a Mac that slept.
        #expect(!update(second: 610, app: "Safari", idle: 40))
        for second in stride(from: 615.0, through: 920, by: 5) { _ = update(second: second, app: "Safari") }
        #expect(update(second: 925, app: "Safari"))
        #expect(!update(second: 930, app: "Safari", distraction: true))
        for second in stride(from: 935.0, through: 1240, by: 5) { _ = update(second: second, app: "Safari") }
        #expect(update(second: 1245, app: "Safari"))
        #expect(!update(second: 5000, app: "Safari"))
    }

    @Test func breakpointIsAnAppSwitchAPauseOrComingBack() {
        #expect(TrollBreakpointDetector.isBreakpoint(didFrontApplicationChange: true, idleSeconds: 1, didUserJustComeBack: false))
        #expect(TrollBreakpointDetector.isBreakpoint(didFrontApplicationChange: false, idleSeconds: 8, didUserJustComeBack: false))
        #expect(TrollBreakpointDetector.isBreakpoint(didFrontApplicationChange: false, idleSeconds: 0, didUserJustComeBack: true))
        #expect(!TrollBreakpointDetector.isBreakpoint(didFrontApplicationChange: false, idleSeconds: 3, didUserJustComeBack: false))
        #expect(TrollBreakpointDetector.isTypingNow(secondsSinceKeyboardInput: 2))
        #expect(!TrollBreakpointDetector.isTypingNow(secondsSinceKeyboardInput: 9))
    }

    // MARK: - Patterns: typing as a tired sign

    /// Feeds the analyzer like the monitor does (every 5 s); returns how many signs came.
    private func type(_ typingAnalyzer: inout TrollTypingFatigueAnalyzer, fromMinute: Double, minutes: Int, keystrokesPerMinute: Int, correctionsPerMinute: Int) -> Int {
        var signCount = 0
        for step in 0..<(minutes * 12) {
            let stepDate = startDate.addingTimeInterval(fromMinute * 60 + Double(step) * 5)
            let correctionsThisStep = (step % 12) < correctionsPerMinute % 12 ? correctionsPerMinute / 12 + 1 : correctionsPerMinute / 12
            if typingAnalyzer.record(keystrokes: keystrokesPerMinute / 12, corrections: correctionsThisStep, at: stepDate) { signCount += 1 }
        }
        return signCount
    }

    @Test func typingSlowerWithMoreCorrectionsThanUsualIsOneTiredSign() {
        // 45 minutes at this user's usual pace (300 keys a minute, 12 corrections = 4 %).
        var typingAnalyzer = TrollTypingFatigueAnalyzer()
        #expect(type(&typingAnalyzer, fromMinute: 0, minutes: 45, keystrokesPerMinute: 300, correctionsPerMinute: 12) == 0)
        // Then 25 minutes clearly slower (216 = 72 %) and with 24 corrections (11 %).
        #expect(type(&typingAnalyzer, fromMinute: 45, minutes: 25, keystrokesPerMinute: 216, correctionsPerMinute: 24) == 1)
        let comparison = typingAnalyzer.comparison(at: startDate.addingTimeInterval(70 * 60))
        #expect(comparison?.isSlowerAndLessAccurate == true)
        // Kept on disk and read back unchanged.
        let savedAnalyzerData = (try? JSONEncoder().encode(typingAnalyzer)) ?? Data()
        #expect((try? JSONDecoder().decode(TrollTypingFatigueAnalyzer.self, from: savedAnalyzerData)) == typingAnalyzer)

        // Slower but just as accurate (thinking, not tired): no sign.
        var carefulAnalyzer = TrollTypingFatigueAnalyzer()
        _ = type(&carefulAnalyzer, fromMinute: 0, minutes: 45, keystrokesPerMinute: 300, correctionsPerMinute: 12)
        #expect(type(&carefulAnalyzer, fromMinute: 45, minutes: 25, keystrokesPerMinute: 216, correctionsPerMinute: 9) == 0)
        // More corrections at full speed: no sign either.
        var hastyAnalyzer = TrollTypingFatigueAnalyzer()
        _ = type(&hastyAnalyzer, fromMinute: 0, minutes: 45, keystrokesPerMinute: 300, correctionsPerMinute: 12)
        #expect(type(&hastyAnalyzer, fromMinute: 45, minutes: 25, keystrokesPerMinute: 300, correctionsPerMinute: 36) == 0)
        // Too little typing so far to know the habit: nothing is judged.
        var newAnalyzer = TrollTypingFatigueAnalyzer()
        _ = type(&newAnalyzer, fromMinute: 0, minutes: 10, keystrokesPerMinute: 300, correctionsPerMinute: 12)
        #expect(type(&newAnalyzer, fromMinute: 10, minutes: 25, keystrokesPerMinute: 216, correctionsPerMinute: 24) == 0)
        // A few shortcuts are not typing: such minutes are not counted at all.
        var quietAnalyzer = TrollTypingFatigueAnalyzer()
        _ = type(&quietAnalyzer, fromMinute: 0, minutes: 30, keystrokesPerMinute: 24, correctionsPerMinute: 0)
        #expect(quietAnalyzer.activeMinutes.isEmpty)
    }

    @Test func aTypingSignCountsLikeAYawn() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = wellbeingCoach.ingest(scenarioSample(minute: 0))
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 2, newDrowsinessLevels: [.drowsy])).isEmpty)
        var typingSignSample = scenarioSample(minute: 3)
        typingSignSample.newTypingFatigueSigns = 1
        #expect(wellbeingCoach.ingest(typingSignSample) == [.careReminderDue(.lookingTired(eyeClosures: 1, yawns: 0, typingSigns: 1))])
        // When the typing is all Troll saw, it says so — not "your eyes keep closing".
        let typingOnlySentence = TrollCareMessageWriter.fallbackSpokenReminder(for: .lookingTired(eyeClosures: 0, yawns: 0, typingSigns: 2), replyInIndonesian: false)
        #expect(typingOnlySentence.hasPrefix("Sir, your typing has slowed down"))
        #expect(TrollCareMessageWriter.fallbackSpokenReminder(for: .lookingTired(eyeClosures: 1, yawns: 0, typingSigns: 1), replyInIndonesian: false).hasPrefix("Sir, your eyes keep closing"))
    }

    // MARK: - Patterns: meal time

    private func utcDate(day: Int, hour: Int, minute: Int) -> Date {
        var dateComponents = DateComponents()
        dateComponents.year = 2026; dateComponents.month = 11; dateComponents.day = day
        dateComponents.hour = hour; dateComponents.minute = minute
        dateComponents.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: dateComponents)!
    }

    @Test func mealQuestionComesOnceWellPastTheUsualTimeAndLearnsThatTime() {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        var mealTracker = TrollMealTracker()
        // Lunch is assumed at 12:30 until Troll knows better: asked from 13:00.
        #expect(mealTracker.dueMeal(now: utcDate(day: 16, hour: 12, minute: 50), sittingMinutes: 90, calendar: utcCalendar) == nil)
        #expect(mealTracker.dueMeal(now: utcDate(day: 16, hour: 13, minute: 5), sittingMinutes: 90, calendar: utcCalendar) == .lunch)
        // Just sat down: not asked.
        #expect(mealTracker.dueMeal(now: utcDate(day: 16, hour: 13, minute: 5), sittingMinutes: 10, calendar: utcCalendar) == nil)
        // Much later it is no longer a lunch question.
        #expect(mealTracker.dueMeal(now: utcDate(day: 16, hour: 15, minute: 10), sittingMinutes: 90, calendar: utcCalendar) == nil)
        // Asked once per meal and day.
        mealTracker.markAsked(.lunch, at: utcDate(day: 16, hour: 13, minute: 5), calendar: utcCalendar)
        #expect(mealTracker.dueMeal(now: utcDate(day: 16, hour: 13, minute: 30), sittingMinutes: 90, calendar: utcCalendar) == nil)
        #expect(mealTracker.dueMeal(now: utcDate(day: 16, hour: 19, minute: 40), sittingMinutes: 90, calendar: utcCalendar) == .dinner)
        #expect(mealTracker.dueMeal(now: utcDate(day: 17, hour: 13, minute: 5), sittingMinutes: 90, calendar: utcCalendar) == .lunch)

        // A 40-minute break from 12:10 already was lunch: nothing to ask.
        var fedTracker = TrollMealTracker()
        fedTracker.recordBreak(startDate: utcDate(day: 16, hour: 12, minute: 10), minutes: 40, calendar: utcCalendar)
        #expect(fedTracker.dueMeal(now: utcDate(day: 16, hour: 13, minute: 30), sittingMinutes: 35, calendar: utcCalendar) == nil)
        // A 5-minute break is not a meal.
        var snackTracker = TrollMealTracker()
        snackTracker.recordBreak(startDate: utcDate(day: 16, hour: 12, minute: 10), minutes: 5, calendar: utcCalendar)
        #expect(snackTracker.dueMeal(now: utcDate(day: 16, hour: 13, minute: 30), sittingMinutes: 35, calendar: utcCalendar) == .lunch)

        // Three lunches around 13:40 on earlier days: that is this user's lunch time.
        var learningTracker = TrollMealTracker()
        learningTracker.recordBreak(startDate: utcDate(day: 12, hour: 13, minute: 35), minutes: 30, calendar: utcCalendar)
        learningTracker.recordBreak(startDate: utcDate(day: 13, hour: 13, minute: 40), minutes: 25, calendar: utcCalendar)
        #expect(learningTracker.usualMinuteOfDay(for: .lunch, now: utcDate(day: 16, hour: 9, minute: 0), calendar: utcCalendar) == 12 * 60 + 30)
        learningTracker.recordBreak(startDate: utcDate(day: 14, hour: 13, minute: 50), minutes: 45, calendar: utcCalendar)
        #expect(learningTracker.usualMinuteOfDay(for: .lunch, now: utcDate(day: 16, hour: 9, minute: 0), calendar: utcCalendar) == 13 * 60 + 40)
        #expect(learningTracker.dueMeal(now: utcDate(day: 16, hour: 13, minute: 30), sittingMinutes: 90, calendar: utcCalendar) == nil)
        #expect(learningTracker.dueMeal(now: utcDate(day: 16, hour: 14, minute: 15), sittingMinutes: 90, calendar: utcCalendar) == .lunch)
        let savedTrackerData = (try? JSONEncoder().encode(learningTracker)) ?? Data()
        #expect((try? JSONDecoder().decode(TrollMealTracker.self, from: savedTrackerData)) == learningTracker)
    }

    @Test func mealQuestionGoesThroughTheCoachAndCanBeSwitchedOff() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = wellbeingCoach.ingest(scenarioSample(minute: 0))
        var lunchSample = scenarioSample(minute: 5)
        lunchSample.dueMeal = .lunch
        #expect(wellbeingCoach.ingest(lunchSample) == [.careReminderDue(.mealTime(.lunch))])
        var switchedOffCoach = coachWithout([.sittingBreak, .eyeRest, .meal])
        _ = switchedOffCoach.ingest(scenarioSample(minute: 0))
        #expect(switchedOffCoach.ingest(lunchSample).isEmpty)
        #expect(TrollCareMessageWriter.fallbackSpokenReminder(for: .mealTime(.dinner), replyInIndonesian: true) == "Pak, sudah lewat jam makan malam dan Anda belum beranjak. Sudah makan?")
        #expect(TrollCareHistoryEntry.reasonKind(for: .mealTime(.lunch)) == "meal")
    }

    // MARK: - Patterns: brow measure, recap, encouragement

    @Test func browGapShrinksWhenTheBrowsComeDown() {
        let leftEye = [CGPoint(x: 100, y: 200), CGPoint(x: 120, y: 204), CGPoint(x: 140, y: 200), CGPoint(x: 120, y: 196)]
        let rightEye = leftEye.map { CGPoint(x: $0.x + 80, y: $0.y) }
        func brows(aboveEyeBy height: CGFloat) -> (left: [CGPoint], right: [CGPoint]) {
            let leftBrow = [CGPoint(x: 100, y: 200 + height), CGPoint(x: 120, y: 200 + height), CGPoint(x: 140, y: 200 + height)]
            return (leftBrow, leftBrow.map { CGPoint(x: $0.x + 80, y: $0.y) })
        }
        let relaxedBrows = brows(aboveEyeBy: 20)
        let loweredBrows = brows(aboveEyeBy: 12)
        let relaxedGap = TrollBrowMeasure.browEyeGap(leftEyebrowPoints: relaxedBrows.left, leftEyePoints: leftEye, rightEyebrowPoints: relaxedBrows.right, rightEyePoints: rightEye)
        let loweredGap = TrollBrowMeasure.browEyeGap(leftEyebrowPoints: loweredBrows.left, leftEyePoints: leftEye, rightEyebrowPoints: loweredBrows.right, rightEyePoints: rightEye)
        #expect(relaxedGap == 0.5)
        #expect(loweredGap == 0.3)
        #expect(TrollBrowMeasure.browEyeGap(leftEyebrowPoints: [], leftEyePoints: leftEye, rightEyebrowPoints: relaxedBrows.right, rightEyePoints: rightEye) == nil)
    }

    @Test func dailyRecapCountsTheTaggedLog() {
        let plusEight = TimeZone(secondsFromGMT: 8 * 3600)!
        func line(_ tag: TrollCareLogTag, _ text: String, _ values: [(key: String, value: String)] = []) -> String {
            TrollCareLogFormat.line(date: startDate, tag: tag, text: text, values: values + [("focus", "80")], timeZone: plusEight)
        }
        let logLines = [
            line(.started, "Troll Care started"),
            line(.eyesClosed, "Eyes closed 3 s (drowsy)", [("seconds", "3.1"), ("level", "drowsy")]),
            line(.eyesClosed, "Eyes closed 15 s (microsleep)", [("seconds", "15.0"), ("level", "microsleep")]),
            line(.yawn, "Yawn"),
            line(.asked, "Asked: Sir, 30 minutes | break?", [("scenario", "sittingBreak")]),
            line(.answered, "You said yes", [("answer", "yes")]),
            line(.asked, "Asked: tired?", [("scenario", "tired")]),
            line(.answered, "You said no / later", [("answer", "no")]),
            line(.breakEnded, "Break over — 12 min away", [("minutes", "12")]),
            line(.breakEnded, "Break over — 6 min away", [("minutes", "6")]),
            line(.noticeShown, "Eye rest", [("scenario", "eyeRest")]),
            line(.noticeShown, "Too close", [("scenario", "tooClose")]),
            line(.heeded, "Eye rest followed", [("scenario", "eyeRest")]),
            line(.said, "Said: Sir, you're very close", [("scenario", "tooClose")]),
            line(.said, "Said: Welcome back, sir.", [("scenario", "welcomeBack")]),
            line(.rehearsal, "Rehearsal — asked: tired?"),
            "a line that is not a care line"
        ]
        let counts = TrollCareDailyRecap.counts(fromLogLines: logLines)
        #expect(counts == TrollCareDailyRecap.Counts(
            breaks: 2, breakMinutes: 18, longEyeClosures: 1, timesFellAsleep: 1, yawns: 1, phoneEpisodes: 0,
            typingFatigueSigns: 0, questions: 2, yesAnswers: 1, silentNotices: 2, noticesHeeded: 1, spokenReminders: 1
        ))
        #expect(TrollCareDailyRecap.text(counts: counts, deskMinutes: 320) == "Troll Care yesterday: about 5 h 20 min at the desk; 2 breaks (18 min in total); eyes closed for more than 3 s 1 time; fell asleep at the desk 1 time; 1 yawn; Troll asked 2 questions (1 answered yes); 2 silent reminders, 1 followed without a word, 1 had to be said out loud.")
        // A sentence with a "|" in it does not confuse the numbers.
        #expect(TrollCareDailyRecap.parse(logLine: logLines[4])?.values["scenario"] == "sittingBreak")
        // Nothing happened and Troll was not running: no recap at all.
        #expect(TrollCareDailyRecap.text(counts: TrollCareDailyRecap.Counts(), deskMinutes: nil) == nil)
        #expect(TrollCareDailyRecap.text(counts: TrollCareDailyRecap.Counts(), deskMinutes: 45) == "Troll Care yesterday: about 45 min at the desk; no real break.")
    }

    @Test func dayHistoryCountsTimeAtTheMacAndEachSignOnce() {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let firstDayStart = utcCalendar.startOfDay(for: startDate)
        func row(_ rowKind: String, signKind: String? = nil, hoursIntoFirstDay: Double) -> TrollCareDatasetRow {
            TrollCareDatasetRow(
                date: firstDayStart.addingTimeInterval(hoursIntoFirstDay * 3600), rowKind: rowKind,
                reasonKind: nil, signKind: signKind, answer: nil, features: sampleFeatures()
            )
        }
        let datasetRows = [
            // The second day comes first in the file: the result is sorted anyway.
            row("periodic", hoursIntoFirstDay: 24 + 9),
            row("periodic", hoursIntoFirstDay: 10),
            row("periodic", hoursIntoFirstDay: 10.1),
            row("periodic", hoursIntoFirstDay: 10.2),
            // One closure that grew to 15 s and then ended is ONE closure.
            row("sign", signKind: "eyesClosed3s", hoursIntoFirstDay: 11),
            row("sign", signKind: "eyesClosed15s", hoursIntoFirstDay: 11.001),
            row("sign", signKind: "eyesClosedEnded", hoursIntoFirstDay: 11.002),
            row("sign", signKind: "yawn", hoursIntoFirstDay: 12),
            row("sign", signKind: "yawn", hoursIntoFirstDay: 13),
            row("sign", signKind: "headDown", hoursIntoFirstDay: 14),
            row("sign", signKind: "typingFatigue", hoursIntoFirstDay: 15),
            // Answers are neither time nor signs.
            row("check", hoursIntoFirstDay: 16),
            row("feedback", hoursIntoFirstDay: 16.5)
        ]
        let historyDays = TrollCareDayHistory.days(fromDatasetRows: datasetRows, calendar: utcCalendar)
        #expect(historyDays == [
            TrollCareDayHistory.Day(dayStart: firstDayStart, deskMinutes: 15, longEyeClosures: 1, yawns: 2, headDownEpisodes: 1, typingSlowdowns: 1),
            TrollCareDayHistory.Day(dayStart: firstDayStart.addingTimeInterval(24 * 3600), deskMinutes: 5)
        ])
        #expect(TrollCareDayHistory.days(fromDatasetRows: [], calendar: utcCalendar).isEmpty)
        #expect(TrollCareDayHistory.factsText(for: historyDays[0]) == "15 min at the Mac · 1 eye closure over 3 s · 2 yawns · 1 time head down · 1 typing slowdown")
        #expect(TrollCareDayHistory.factsText(for: TrollCareDayHistory.Day(dayStart: firstDayStart)) == "no time at the Mac recorded")
    }

    // MARK: - Body, phone and zoning out (TrollBodySignals.swift)

    /// Seated at the laptop: shoulders 0.3 apart low in the picture, wrists at the sides.
    private func seatedBody(atSecond second: Double) -> TrollBodyReading {
        TrollBodyReading(
            date: startDate.addingTimeInterval(second),
            nose: CGPoint(x: 0.5, y: 0.45), neck: CGPoint(x: 0.5, y: 0.7),
            leftShoulder: CGPoint(x: 0.35, y: 0.75), rightShoulder: CGPoint(x: 0.65, y: 0.75),
            leftWrist: CGPoint(x: 0.3, y: 0.95), rightWrist: CGPoint(x: 0.7, y: 0.95)
        )
    }

    @Test func armsAboveTheShouldersAreRaisedArmsAtTheSidesAreNot() {
        var armsUp = seatedBody(atSecond: 0)
        armsUp.leftWrist = CGPoint(x: 0.3, y: 0.55)
        #expect(TrollBodyGeometry.areArmsRaised(armsUp))
        var wristAtShoulderHeight = seatedBody(atSecond: 0)
        wristAtShoulderHeight.leftWrist = CGPoint(x: 0.3, y: 0.70)
        #expect(!TrollBodyGeometry.areArmsRaised(wristAtShoulderHeight))
        // Above the nose counts even when the face sits low in the picture.
        var aboveTheNose = seatedBody(atSecond: 0)
        aboveTheNose.nose = CGPoint(x: 0.5, y: 0.62)
        aboveTheNose.rightWrist = CGPoint(x: 0.6, y: 0.61)
        #expect(TrollBodyGeometry.areArmsRaised(aboveTheNose))
        #expect(!TrollBodyGeometry.areArmsRaised(TrollBodyReading.noBody(at: startDate)))
    }

    @Test func standingIsTheTorsoInViewOrTheShouldersRisenFromTheirSeatedPlace() {
        var standingBack = TrollBodyReading(date: startDate, leftShoulder: CGPoint(x: 0.45, y: 0.3), rightShoulder: CGPoint(x: 0.55, y: 0.3))
        standingBack.leftHip = CGPoint(x: 0.46, y: 0.45)
        standingBack.rightHip = CGPoint(x: 0.54, y: 0.45)
        #expect(TrollBodyGeometry.isTorsoUprightInView(standingBack))
        var hipsTooHigh = standingBack
        hipsTooHigh.leftHip = CGPoint(x: 0.46, y: 0.38)
        hipsTooHigh.rightHip = CGPoint(x: 0.54, y: 0.38)
        #expect(!TrollBodyGeometry.isTorsoUprightInView(hipsTooHigh))
        // Seated, the desk hides the hips.
        #expect(!TrollBodyGeometry.isTorsoUprightInView(seatedBody(atSecond: 0)))

        // Close to the camera: the shoulders rise from where they are while typing.
        var bodyMotionAnalyzer = TrollBodyMotionAnalyzer()
        for readingIndex in 0..<TrollBodyMotionAnalyzer.seatedShoulderReadingsNeeded {
            _ = bodyMotionAnalyzer.update(seatedBody(atSecond: Double(readingIndex) * 0.35), isInputActive: true)
        }
        #expect(bodyMotionAnalyzer.seatedShoulderHeight == 0.75)
        var risen = seatedBody(atSecond: 10)
        risen.leftShoulder = CGPoint(x: 0.35, y: 0.58)
        risen.rightShoulder = CGPoint(x: 0.65, y: 0.58)
        #expect(bodyMotionAnalyzer.looksStanding(risen))
        // Leaning forward a little is not standing.
        risen.leftShoulder = CGPoint(x: 0.35, y: 0.65)
        risen.rightShoulder = CGPoint(x: 0.65, y: 0.65)
        #expect(!bodyMotionAnalyzer.looksStanding(risen))
    }

    @Test func armsUpForThreeSecondsIsOneStretchAtMostOnceAMinute() {
        var bodyMotionAnalyzer = TrollBodyMotionAnalyzer()
        func armsUp(atSecond second: Double) -> TrollBodyReading {
            var armsUpReading = seatedBody(atSecond: second)
            armsUpReading.leftWrist = CGPoint(x: 0.3, y: 0.4)
            armsUpReading.rightWrist = CGPoint(x: 0.7, y: 0.4)
            return armsUpReading
        }
        var stretchEvents: [TrollBodyMotionEvent] = []
        for second in stride(from: 0.0, through: 2.9, by: 0.35) {
            stretchEvents += bodyMotionAnalyzer.update(armsUp(atSecond: second), isInputActive: false)
        }
        #expect(stretchEvents.isEmpty)
        #expect(bodyMotionAnalyzer.update(armsUp(atSecond: 3), isInputActive: false) == [.stretched(seconds: 3)])
        // Still up: no second stretch.
        #expect(bodyMotionAnalyzer.update(armsUp(atSecond: 8), isInputActive: false).isEmpty)
        // Down, then up again within the minute: not yet another one.
        _ = bodyMotionAnalyzer.update(seatedBody(atSecond: 9), isInputActive: false)
        _ = bodyMotionAnalyzer.update(armsUp(atSecond: 20), isInputActive: false)
        #expect(bodyMotionAnalyzer.update(armsUp(atSecond: 24), isInputActive: false).isEmpty)
        // A minute after the first one, a new raise counts.
        _ = bodyMotionAnalyzer.update(seatedBody(atSecond: 64), isInputActive: false)
        _ = bodyMotionAnalyzer.update(armsUp(atSecond: 65), isInputActive: false)
        #expect(bodyMotionAnalyzer.update(armsUp(atSecond: 68), isInputActive: false) == [.stretched(seconds: 3)])
        // Arms held up for more than a minute are still ONE stretch.
        var holdingUpAnalyzer = TrollBodyMotionAnalyzer()
        var holdingUpEvents: [TrollBodyMotionEvent] = []
        for second in stride(from: 0.0, through: 70, by: 0.5) {
            holdingUpEvents += holdingUpAnalyzer.update(armsUp(atSecond: second), isInputActive: false)
        }
        #expect(holdingUpEvents == [.stretched(seconds: 3)])
    }

    @Test func standingUpWalkingAndSittingDownAreEachReportedOnce() {
        var bodyMotionAnalyzer = TrollBodyMotionAnalyzer()
        func standing(atSecond second: Double, shoulderMiddleX: CGFloat) -> TrollBodyReading {
            TrollBodyReading(
                date: startDate.addingTimeInterval(second),
                leftShoulder: CGPoint(x: shoulderMiddleX - 0.05, y: 0.3), rightShoulder: CGPoint(x: shoulderMiddleX + 0.05, y: 0.3),
                leftHip: CGPoint(x: shoulderMiddleX - 0.04, y: 0.45), rightHip: CGPoint(x: shoulderMiddleX + 0.04, y: 0.45)
            )
        }
        #expect(bodyMotionAnalyzer.update(standing(atSecond: 0, shoulderMiddleX: 0.5), isInputActive: false).isEmpty)
        #expect(bodyMotionAnalyzer.update(standing(atSecond: 1, shoulderMiddleX: 0.5), isInputActive: false).isEmpty)
        #expect(bodyMotionAnalyzer.update(standing(atSecond: 2, shoulderMiddleX: 0.5), isInputActive: false) == [.stoodUp])
        #expect(bodyMotionAnalyzer.isStanding)
        // Moving across a fifth of the picture within 3 s: walking, once.
        #expect(bodyMotionAnalyzer.update(standing(atSecond: 3, shoulderMiddleX: 0.6), isInputActive: false).isEmpty)
        #expect(bodyMotionAnalyzer.update(standing(atSecond: 4, shoulderMiddleX: 0.7), isInputActive: false) == [.walking])
        #expect(bodyMotionAnalyzer.update(standing(atSecond: 5, shoulderMiddleX: 0.3), isInputActive: false).isEmpty)
        // Sitting back down: 3 s without the standing look.
        #expect(bodyMotionAnalyzer.update(seatedBody(atSecond: 6), isInputActive: false).isEmpty)
        #expect(bodyMotionAnalyzer.update(seatedBody(atSecond: 8), isInputActive: false).isEmpty)
        #expect(bodyMotionAnalyzer.update(seatedBody(atSecond: 9), isInputActive: false) == [.satDown(standingSeconds: 6)])
        #expect(!bodyMotionAnalyzer.isStanding)
    }

    @Test func bothHandsTogetherInFrontOfTheChestLooksLikeHoldingAPhone() {
        var holding = seatedBody(atSecond: 0)
        holding.leftWrist = CGPoint(x: 0.47, y: 0.85)
        holding.rightWrist = CGPoint(x: 0.55, y: 0.86)
        #expect(TrollBodyGeometry.areHandsTogetherInFrontOfChest(holding))
        // Wrists apart at the sides (typing, resting).
        #expect(!TrollBodyGeometry.areHandsTogetherInFrontOfChest(seatedBody(atSecond: 0)))
        var oneHand = holding
        oneHand.rightWrist = nil
        #expect(!TrollBodyGeometry.areHandsTogetherInFrontOfChest(oneHand))
        var aboveTheFace = holding
        aboveTheFace.leftWrist = CGPoint(x: 0.47, y: 0.40)
        aboveTheFace.rightWrist = CGPoint(x: 0.55, y: 0.41)
        #expect(!TrollBodyGeometry.areHandsTogetherInFrontOfChest(aboveTheFace))
    }

    @Test func thePhoneClassifierIsAskedOnlyWhenAPhoneIsLikely() {
        #expect(TrollPhoneEvidence.shouldClassify(headPitchInRadians: 0.4, areHandsTogether: false, secondsSinceLastClassification: 2))
        #expect(TrollPhoneEvidence.shouldClassify(headPitchInRadians: 0, areHandsTogether: true, secondsSinceLastClassification: 2))
        #expect(!TrollPhoneEvidence.shouldClassify(headPitchInRadians: 0.1, areHandsTogether: false, secondsSinceLastClassification: 2))
        #expect(!TrollPhoneEvidence.shouldClassify(headPitchInRadians: 0.4, areHandsTogether: true, secondsSinceLastClassification: 0.5))
        #expect(TrollPhoneEvidence.isPhoneSeen(phoneConfidence: 0.4))
        #expect(!TrollPhoneEvidence.isPhoneSeen(phoneConfidence: 0.39))
        #expect(!TrollPhoneEvidence.isPhoneSeen(phoneConfidence: nil))
    }

    @Test func aPhoneSeenByTheCameraIsAskedAboutAfterOneHeadDownEpisode() {
        var headDownWithPhone = sample(minute: 2, idleSeconds: 25, isFaceVisible: true)
        headDownWithPhone.lookingDownSeconds = 20
        headDownWithPhone.isPhoneSeenRecently = true
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0, isFaceVisible: true))
        #expect(wellbeingCoach.ingest(headDownWithPhone) == [.careReminderDue(.lookingDownOften(episodes: 1, phoneSeen: true))])
        // No phone seen: one episode is only noted (two are needed).
        headDownWithPhone.isPhoneSeenRecently = false
        var otherCoach = TrollWellbeingCoach()
        _ = otherCoach.ingest(sample(minute: 0, isFaceVisible: true))
        #expect(otherCoach.ingest(headDownWithPhone).isEmpty)
        #expect(TrollCareMessageWriter.fallbackSpokenReminder(for: .lookingDownOften(episodes: 1, phoneSeen: true), replyInIndonesian: false).contains("phone in your hands"))
    }

    /// Feeds the zone-out detector 8 looks a second and a check every 5 s
    /// (hands still since the start); the gaze and head can move per frame.
    private func zoneOutRun(
        seconds: Int,
        gazeAt gazeForFrame: (Int) -> Double = { 0.50 + ($0 % 2 == 0 ? 0.004 : -0.004) },
        headYawAt headYawForFrame: (Int) -> Double = { _ in 0.02 },
        isFaceTowardScreen: Bool = true,
        didFrontWindowChange: Bool = false,
        isVideoOrMeetingInFront: Bool = false
    ) -> (events: [TrollZoneOutEvent], detector: TrollZoneOutDetector) {
        var zoneOutDetector = TrollZoneOutDetector()
        var zoneOutEvents: [TrollZoneOutEvent] = []
        for frameIndex in 0..<(seconds * 8) {
            let frameDate = startDate.addingTimeInterval(Double(frameIndex) / 8)
            zoneOutDetector.recordLook(date: frameDate, gazeRatio: gazeForFrame(frameIndex), headYawInRadians: headYawForFrame(frameIndex), headPitchInRadians: 0.05, areEyesOpen: true)
            if frameIndex % 40 == 39, let zoneOutEvent = zoneOutDetector.update(
                date: frameDate, isFaceTowardScreen: isFaceTowardScreen, idleSeconds: Double(frameIndex) / 8,
                didFrontWindowChange: didFrontWindowChange, isVideoOrMeetingInFront: isVideoOrMeetingInFront
            ) {
                zoneOutEvents.append(zoneOutEvent)
            }
        }
        return (zoneOutEvents, zoneOutDetector)
    }

    @Test func aStillStareOfAMinuteIsZonedOut() {
        var staring = zoneOutRun(seconds: 70)
        #expect(staring.events == [.started])
        #expect(staring.detector.isZonedOut)
        // A key press ends it, with its whole length: it began at the first
        // check with 5 s of still hands (9.875 s).
        #expect(staring.detector.update(date: startDate.addingTimeInterval(72), isFaceTowardScreen: true, idleSeconds: 0, didFrontWindowChange: false, isVideoOrMeetingInFront: false) == .ended(seconds: 72 - 9.875))
        // 50 s is not a minute yet.
        #expect(zoneOutRun(seconds: 50).events.isEmpty)
    }

    @Test func readingAVideoAnotherWindowOrLookingAwayIsNotZonedOut() {
        // Reading: the gaze sweeps along the lines.
        #expect(zoneOutRun(seconds: 90, gazeAt: { 0.35 + 0.3 * Double($0 % 24) / 24 }).events.isEmpty)
        // The head turns now and then.
        #expect(zoneOutRun(seconds: 90, headYawAt: { $0 % 80 < 40 ? 0 : 0.3 }).events.isEmpty)
        #expect(zoneOutRun(seconds: 90, isVideoOrMeetingInFront: true).events.isEmpty)
        #expect(zoneOutRun(seconds: 90, didFrontWindowChange: true).events.isEmpty)
        #expect(zoneOutRun(seconds: 90, isFaceTowardScreen: false).events.isEmpty)
    }

    @Test func bodyAndPhoneEventsAreCountedInTheDaysRecap() {
        func line(_ tag: TrollCareLogTag, _ values: [(key: String, value: String)] = []) -> String {
            TrollCareLogFormat.line(date: startDate, tag: tag, text: tag.meaning, values: values, timeZone: TimeZone(secondsFromGMT: 0)!)
        }
        let counts = TrollCareDailyRecap.counts(fromLogLines: [
            line(.stretched, [("seconds", "3.2")]), line(.stretched, [("seconds", "4.0")]),
            line(.stoodUp), line(.satDown, [("seconds", "40")]), line(.walking),
            line(.phoneSeen, [("confidence", "0.62")]),
            line(.zonedOut, [("seconds", "75")]), line(.zonedOut, [("seconds", "130.5")])
        ])
        #expect(counts.stretches == 2)
        #expect(counts.standUps == 1)
        #expect(counts.phoneSightings == 1)
        #expect(counts.zonedOutEpisodes == 2)
        #expect(counts.zonedOutSeconds == 205)
    }

    @Test func daySquaresDarkenWithTimeAtTheMac() {
        #expect([0, 5, 59, 60, 179, 180, 359, 360, 600].map { TrollCareDayHistory.level(deskMinutes: $0) } == [0, 1, 1, 2, 2, 3, 3, 4, 4])
        #expect(TrollCareDayHistory.durationText(minutes: 45) == "45 min")
        #expect(TrollCareDayHistory.durationText(minutes: 120) == "2 h")
        #expect(TrollCareDayHistory.durationText(minutes: 80) == "1 h 20 min")
    }

    @Test func praiseComesAfterARealBreakAndNotTooOften() {
        #expect(!TrollCareEncouragement.shouldPraiseBreak(awaySeconds: 60, lastPraiseDate: nil, now: startDate))
        #expect(TrollCareEncouragement.shouldPraiseBreak(awaySeconds: 6 * 60, lastPraiseDate: nil, now: startDate))
        #expect(!TrollCareEncouragement.shouldPraiseBreak(awaySeconds: 6 * 60, lastPraiseDate: startDate.addingTimeInterval(-30 * 60), now: startDate))
        #expect(TrollCareEncouragement.shouldPraiseBreak(awaySeconds: 6 * 60, lastPraiseDate: startDate.addingTimeInterval(-91 * 60), now: startDate))
        #expect(TrollCareEncouragement.breakPraiseSentence(awayMinutes: 6, replyInIndonesian: false) == "Good, sir — a real 6-minute break.")
        #expect(TrollCareEncouragement.goingQuietSentence(replyInIndonesian: true).contains("berhenti mengingatkan"))
        // Three "later"s in a row: Troll goes quiet — the moment it says so.
        var wellbeingCoach = TrollWellbeingCoach()
        _ = wellbeingCoach.ingest(sample(minute: 0))
        for askMinute in [30.0, 41, 52] {
            #expect(!wellbeingCoach.isQuietAboutBreaks)
            _ = wellbeingCoach.ingest(sample(minute: askMinute))
            wellbeingCoach.recordReminderAnswer(acceptedBreak: false, at: startDate.addingTimeInterval(askMinute * 60 + 10))
        }
        #expect(wellbeingCoach.isQuietAboutBreaks)
    }

    // MARK: - Care self-review (TrollCareSelfReview.swift)

    @Test func reviewKeepsLessonsAndMovesSettingsOnlyInsideTheFences() {
        var wellbeingSettings = TrollWellbeingSettings()
        var careLessons = TrollCareLessons()
        let careReview = TrollCareReview(
            lessons: ["3 of 4 eye-rest notices before 10:00 were followed without a word.", "  ", "Second lesson\nwith a line break.", "Third.", "A fourth one is too many."],
            proposedAdjustments: [
                .init(settingName: "eyeRestMinutes", value: 40, reason: "ignored 5 of 6 times at 20 min"),          // far away → one step only
                .init(settingName: "sittingLimitMinutes", value: 90, reason: "not on the list"),                    // not adjustable
                .init(settingName: "secondsAwayBeforeGreeting", value: 5, reason: "below the range"),               // already at the lowest allowed
                .init(settingName: "eyeRestMinutes", value: 15, reason: "the same setting twice"),
                .init(settingName: "minutesBetweenGentleReminders", value: .nan, reason: "not a number"),
                .init(settingName: "minutesBetweenGentleReminders", value: 12, reason: "two reminders close together were both ignored"),
                .init(settingName: "maximumFocusHoldMinutes", value: 15, reason: "a third change in one review")
            ]
        )
        let appliedAdjustments = careLessons.take(careReview, settings: &wellbeingSettings, at: startDate)
        #expect(appliedAdjustments.map(\.settingName) == ["eyeRestMinutes", "minutesBetweenGentleReminders"])
        #expect(wellbeingSettings.eyeRestMinutes == 25)
        #expect(wellbeingSettings.minutesBetweenNudges == 12)
        // Untouched: not on the list, already at the edge, or the third change.
        #expect(wellbeingSettings.sittingLimitMinutes == 30)
        #expect(wellbeingSettings.awaySecondsBeforeWelcomeBack == 30)
        #expect(wellbeingSettings.maximumFocusHoldMinutes == 10)
        #expect(wellbeingSettings.disabledScenarios.isEmpty)
        // Lessons: at most three, one line each, empty ones dropped.
        #expect(careLessons.lessons.map(\.text) == ["3 of 4 eye-rest notices before 10:00 were followed without a word.", "Second lesson with a line break."])
        #expect(TrollCareSelfReview.describe(appliedAdjustments[0]) == "minutes on the screen before the eye-rest reminder: 20 → 25 — ignored 5 of 6 times at 20 min")

        // Review after review, a setting never leaves its range.
        for _ in 0..<10 {
            _ = careLessons.take(TrollCareReview(lessons: [], proposedAdjustments: [.init(settingName: "eyeRestMinutes", value: 500, reason: "")]), settings: &wellbeingSettings, at: startDate)
        }
        #expect(wellbeingSettings.eyeRestMinutes == 40)
        #expect(careLessons.appliedAdjustments.count <= TrollCareLessons.maximumLessonsKept)
    }

    @Test func whatTrollLearnedSurvivesARestartAndCanBeForgotten() {
        var wellbeingSettings = TrollWellbeingSettings()
        var careLessons = TrollCareLessons()
        _ = careLessons.take(TrollCareReview(lessons: ["A lesson."], proposedAdjustments: [.init(settingName: "secondsBeforeSpeakingAfterNotice", value: 180, reason: "")]), settings: &wellbeingSettings, at: startDate)
        careLessons.markReviewed(dayKey: "2027-01-15")
        #expect(wellbeingSettings.secondsAfterSilentNoticeBeforeSpeaking == 180)

        let lessonsEncoder = JSONEncoder(); lessonsEncoder.dateEncodingStrategy = .iso8601
        let lessonsDecoder = JSONDecoder(); lessonsDecoder.dateDecodingStrategy = .iso8601
        let savedLessons = (try? lessonsDecoder.decode(TrollCareLessons.self, from: (try? lessonsEncoder.encode(careLessons)) ?? Data()))
        #expect(savedLessons == careLessons)
        var settingsAfterRestart = TrollWellbeingSettings()
        savedLessons?.applyLearnedValues(to: &settingsAfterRestart)
        #expect(settingsAfterRestart.secondsAfterSilentNoticeBeforeSpeaking == 180)

        // A file someone edited by hand cannot push a setting outside its range.
        let editedFile = #"{"lessons":[],"appliedAdjustments":[],"learnedValues":{"eyeRestMinutes":300,"sittingLimitMinutes":5}}"#.data(using: .utf8)!
        var settingsFromEditedFile = TrollWellbeingSettings()
        (try? lessonsDecoder.decode(TrollCareLessons.self, from: editedFile))?.applyLearnedValues(to: &settingsFromEditedFile)
        #expect(settingsFromEditedFile == TrollWellbeingSettings())

        // "Forget": everything back to how Troll ships; the day stays marked as reviewed.
        careLessons.forgetEverything(settings: &wellbeingSettings)
        #expect(wellbeingSettings == TrollWellbeingSettings())
        #expect(careLessons.lessons.isEmpty && careLessons.learnedValues.isEmpty && careLessons.appliedAdjustments.isEmpty)
        #expect(careLessons.lastReviewedDayKey == "2027-01-15")
    }

    @Test func theReviewerGetsNumbersButNoSentences() {
        let plusEight = TimeZone(secondsFromGMT: 8 * 3600)!
        func line(_ tag: TrollCareLogTag, _ text: String, _ values: [(key: String, value: String)]) -> String {
            TrollCareLogFormat.line(date: startDate, tag: tag, text: text, values: values, timeZone: plusEight)
        }
        let logLines = [
            line(.asked, "Asked: Sir, you've been at it for 30 minutes.", [("scenario", "sittingBreak"), ("focus", "80")]),
            line(.answered, "You said no / later", [("answer", "no"), ("focus", "82")]),
            line(.noted, "Noted: You were editing the thesis chapter in Word", [("focus", "70")]),
            line(.eyesStillClosed, "Eyes still closed 6 s", [("seconds", "6")]),
            line(.rehearsal, "Rehearsal — asked: tired?", [("focus", "70")]),
            line(.noticeShown, "Shown silently: Eye rest — look far away for 20 s", [("scenario", "eyeRest"), ("focus", "90")]),
            line(.heeded, "You followed “Eye rest” without a word from Troll", [("scenario", "eyeRest")])
        ]
        let reviewableLines = TrollCareSelfReview.reviewableLines(fromLogLines: logLines)
        #expect(reviewableLines == [
            "16:00:00 [asked] scenario=sittingBreak focus=80",
            "16:00:00 [answered] answer=no focus=82",
            "16:00:00 [notice_shown] scenario=eyeRest focus=90",
            "16:00:00 [heeded] scenario=eyeRest"
        ])
        let message = TrollCareSelfReview.userMessage(
            dayKey: "2027-01-15", reviewableLines: reviewableLines,
            counts: TrollCareDailyRecap.counts(fromLogLines: logLines), deskMinutes: 120,
            settings: TrollWellbeingSettings(), lessons: TrollCareLessons()
        )
        // Nothing Troll said and nothing about the user's work is in what leaves the Mac.
        #expect(!message.contains("Sir") && !message.contains("thesis") && !message.contains("Word"))
        #expect(message.contains("- eyeRestMinutes: now 20, allowed 15–40, largest step 5"))
        #expect(message.contains("16:00:00 [heeded] scenario=eyeRest"))
        #expect(TrollCareSelfReview.systemPrompt.contains("JSON only"))
    }

    @Test func reviewHappensOncePerDayAndOnlyWhenThereIsSomethingToLearn() {
        var careLessons = TrollCareLessons()
        #expect(TrollCareSelfReview.shouldReview(dayKey: "2027-01-15", lessons: careLessons, reviewableLineCount: 20))
        #expect(!TrollCareSelfReview.shouldReview(dayKey: "2027-01-15", lessons: careLessons, reviewableLineCount: 3))
        careLessons.markReviewed(dayKey: "2027-01-15")
        #expect(!TrollCareSelfReview.shouldReview(dayKey: "2027-01-15", lessons: careLessons, reviewableLineCount: 20))
        #expect(TrollCareSelfReview.shouldReview(dayKey: "2027-01-16", lessons: careLessons, reviewableLineCount: 20))
    }

    @Test func theModelsAnswerIsReadAlsoWhenWrappedAndRefusedWhenItIsNotJSON() {
        let wrappedReply = "Here is my review:\n```json\n{\"lessons\": [\"4 of 5 break questions before 11:00 were answered later.\"], \"adjustments\": [{\"setting\": \"eyeRestMinutes\", \"value\": 25, \"reason\": \"ignored\"}, {\"setting\": \"broken\"}]}\n```"
        let careReview = TrollCareSelfReview.parse(modelReply: wrappedReply)
        #expect(careReview?.lessons == ["4 of 5 break questions before 11:00 were answered later."])
        #expect(careReview?.proposedAdjustments == [.init(settingName: "eyeRestMinutes", value: 25, reason: "ignored")])
        #expect(TrollCareSelfReview.parse(modelReply: "{}") == TrollCareReview())
        #expect(TrollCareSelfReview.parse(modelReply: "I could not find anything.") == nil)
        #expect(TrollCareSelfReview.parse(modelReply: "{ not json }") == nil)
    }

    // MARK: - Accuracy: lowered eyes are not closed eyes (log of 2026-11-16)

    private func eyeFrame(at date: Date, eyeOpenness: Double, isInputActive: Bool) -> TrollFaceReading {
        var eyeFrame = openFace(at: date, eyeOpenness: eyeOpenness)
        eyeFrame.isInputActive = isInputActive
        return eyeFrame
    }

    @Test func loweredEyesWhileTheHandsAreBusyAreNotClosedEyes() {
        // The numbers of that morning: open level 0.45, lowered eyes 0.22 (below 0.6 × 0.45 = 0.27).
        var attentionAnalyzer = TrollAttentionAnalyzer()
        var frameDate = startDate
        func feed(frames: Int, eyeOpenness: Double, isInputActive: Bool) -> [TrollAttentionResult] {
            var results: [TrollAttentionResult] = []
            for _ in 0..<frames {
                results.append(attentionAnalyzer.analyze(eyeFrame(at: frameDate, eyeOpenness: eyeOpenness, isInputActive: isInputActive)))
                frameDate = frameDate.addingTimeInterval(0.125)
            }
            return results
        }
        _ = feed(frames: 40, eyeOpenness: 0.45, isInputActive: false)
        #expect(attentionAnalyzer.openEyeLevel == 0.45)

        // 12 seconds of typing with lowered eyes: never a closure, never drowsy.
        let whileTyping = feed(frames: 96, eyeOpenness: 0.22, isInputActive: true)
        #expect(whileTyping.allSatisfy { $0.newlyReachedDrowsiness == nil && $0.eyesClosedSeconds == 0 })
        // …and Troll has learned what this user's awake eyes look like.
        #expect(attentionAnalyzer.awakeLowOpenness == 0.22)
        #expect(abs((attentionAnalyzer.closedBelowOpenness ?? 0) - 0.2025) < 0.0001)

        // The same lowered eyes while only reading (hands still): open now.
        let whileReading = feed(frames: 40, eyeOpenness: 0.22, isInputActive: false)
        #expect(whileReading.allSatisfy { $0.areEyesOpen && $0.newlyReachedDrowsiness == nil })

        // Really closed eyes with still hands: drowsy after 3 seconds, as before.
        let reallyClosed = feed(frames: 27, eyeOpenness: 0.12, isInputActive: false)
        #expect(reallyClosed.compactMap(\.newlyReachedDrowsiness) == [.drowsy])
    }

    @Test func closedEyesAreStillSeenWhenAwakeEyesAreVeryNarrow() {
        // Last night's numbers: open level 0.308, closed eyes 0.125. Even if the
        // awake-eyes level came out very low (many blinks while typing), the
        // closed line never drops under 45 % of the open level (0.139).
        var attentionAnalyzer = TrollAttentionAnalyzer()
        var frameDate = startDate
        for _ in 0..<40 {
            _ = attentionAnalyzer.analyze(eyeFrame(at: frameDate, eyeOpenness: 0.308, isInputActive: false))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        for _ in 0..<96 {
            _ = attentionAnalyzer.analyze(eyeFrame(at: frameDate, eyeOpenness: 0.11, isInputActive: true))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(abs((attentionAnalyzer.closedBelowOpenness ?? 0) - 0.308 * 0.45) < 0.0001)
        var reachedLevels: [TrollDrowsinessLevel] = []
        for _ in 0..<27 {
            if let reachedLevel = attentionAnalyzer.analyze(eyeFrame(at: frameDate, eyeOpenness: 0.125, isInputActive: false)).newlyReachedDrowsiness { reachedLevels.append(reachedLevel) }
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(reachedLevels == [.drowsy])
    }

    @Test func eyesClosedHalfTheMinuteWithBusyHandsMeansTheLevelsAreWrong() {
        var attentionAnalyzer = TrollAttentionAnalyzer()
        var frameDate = startDate
        for _ in 0..<40 {
            _ = attentionAnalyzer.analyze(eyeFrame(at: frameDate, eyeOpenness: 0.45, isInputActive: false))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        // Eyes at 0.24 ("closed" by the 0.27 line), a key now and then.
        var relearnedAtFrame: Int?
        var sawDrowsiness = false
        for frameIndex in 0..<60 {
            let attentionResult = attentionAnalyzer.analyze(eyeFrame(at: frameDate, eyeOpenness: 0.24, isInputActive: frameIndex % 16 == 0))
            if attentionResult.newlyReachedDrowsiness != nil { sawDrowsiness = true }
            if attentionResult.didRelearnEyeLevels, relearnedAtFrame == nil { relearnedAtFrame = frameIndex }
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        // As soon as 40 frames have been judged (5 s; frames before the open level was
        // known are not judged), 36 of them read "closed" although a key was pressed
        // every 2 seconds → learned again, and no drowsy sign in between.
        #expect(relearnedAtFrame == 38)
        #expect(!sawDrowsiness)
        // After learning again these eyes are simply this user's open eyes.
        var resultsAfterRelearning: [TrollAttentionResult] = []
        for _ in 0..<60 {
            resultsAfterRelearning.append(attentionAnalyzer.analyze(eyeFrame(at: frameDate, eyeOpenness: 0.24, isInputActive: false)))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(resultsAfterRelearning.allSatisfy { $0.areEyesOpen })
        #expect(attentionAnalyzer.openEyeLevel == 0.24)
    }

    @Test func notTiredIsBelievedForTwentyMinutesAndOldYawnsAreNotMentioned() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = wellbeingCoach.ingest(scenarioSample(minute: 0))
        _ = wellbeingCoach.ingest(scenarioSample(minute: 2, newDrowsinessLevels: [.drowsy]))
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 3, newDrowsinessLevels: [.drowsy])) == [.careReminderDue(.lookingTired(eyeClosures: 2, yawns: 0))])
        // "No, I'm not tired."
        wellbeingCoach.finishCheck()
        wellbeingCoach.muteTiredChecks(at: startDate.addingTimeInterval(3 * 60 + 10))
        _ = wellbeingCoach.ingest(scenarioSample(minute: 9, newDrowsinessLevels: [.drowsy]))
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 10, newDrowsinessLevels: [.drowsy])).isEmpty)
        _ = wellbeingCoach.ingest(scenarioSample(minute: 22, newDrowsinessLevels: [.drowsy]))
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 23, newDrowsinessLevels: [.drowsy])).isEmpty)
        // Twenty minutes after the "no" (from 23:10) a new sign is asked about again.
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 24, newDrowsinessLevels: [.drowsy])) == [.careReminderDue(.lookingTired(eyeClosures: 3, yawns: 0))])
        // Falling asleep is never muted.
        var mutedCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = mutedCoach.ingest(scenarioSample(minute: 0))
        mutedCoach.muteTiredChecks(at: startDate)
        #expect(mutedCoach.ingest(scenarioSample(minute: 1, newDrowsinessLevels: [.microsleep])) == [.careReminderDue(.dozingOff(.microsleep))])

        // A yawn counts as a sign for 10 minutes, but "you're yawning" is only said about a fresh one.
        var yawningCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = yawningCoach.ingest(scenarioSample(minute: 0))
        var yawnSample = scenarioSample(minute: 1)
        yawnSample.newYawns = 1
        #expect(yawningCoach.ingest(yawnSample).isEmpty)
        #expect(yawningCoach.ingest(scenarioSample(minute: 6, newDrowsinessLevels: [.drowsy])) == [.careReminderDue(.lookingTired(eyeClosures: 1, yawns: 0))])
        var freshYawnCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = freshYawnCoach.ingest(scenarioSample(minute: 0))
        var freshYawnSample = scenarioSample(minute: 5)
        freshYawnSample.newYawns = 1
        _ = freshYawnCoach.ingest(freshYawnSample)
        #expect(freshYawnCoach.ingest(scenarioSample(minute: 6, newDrowsinessLevels: [.drowsy])) == [.careReminderDue(.lookingTired(eyeClosures: 1, yawns: 1))])
    }

    // MARK: - What the voice model is told, and the one status

    @Test func careMessageTellsTheVoiceModelWhatToSayWhyAndWhatNext() {
        let breakQuestion = TrollCareMessage(kind: .ask, sentence: "Sir, 30 minutes at the desk. A five-minute break?", facts: "The user has been at the computer for 30 minutes without a break.")
        #expect(breakQuestion.directiveText == """
        [TROLL CARE · ASK] From Troll's own sensors — the user did not say this.
        Say this now, warmly and briefly: "Sir, 30 minutes at the desk. A five-minute break?"
        Why (the only facts you may give if the user asks why — never invent others): The user has been at the computer for 30 minutes without a break.
        Then wait for the user's clear yes or no to THIS question and call answer_permission with it. Anything they said before you asked is not the answer.
        """)
        #expect(breakQuestion.expectsAnswer)
        let eyeRestSentence = TrollCareMessage(kind: .say, sentence: "Sir, look far away for 20 seconds.", facts: TrollCareMessage.facts(for: .eyeRest, settings: TrollWellbeingSettings()))
        #expect(!eyeRestSentence.expectsAnswer)
        #expect(eyeRestSentence.directiveText.hasPrefix("[TROLL CARE · SAY]"))
        #expect(eyeRestSentence.directiveText.contains("towards the screen for 20 minutes"))
        #expect(eyeRestSentence.directiveText.contains("No answer is needed"))
        #expect(!eyeRestSentence.directiveText.contains("answer_permission"))
        let fellAsleep = TrollCareMessage(kind: .warn, sentence: "Sir, I think you dozed off.")
        #expect(fellAsleep.directiveText.contains("Say this at once, clearly"))
        #expect(fellAsleep.directiveText.contains("do not invent a reason"))
        // A session Troll Care opens itself: the same three parts, and no greeting.
        #expect(breakQuestion.sessionOpeningSection.contains("NOT BY THE USER"))
        #expect(breakQuestion.sessionOpeningSection.contains("\"Sir, 30 minutes at the desk. A five-minute break?\""))
        #expect(breakQuestion.sessionOpeningSection.contains("30 minutes without a break"))
        #expect(breakQuestion.sessionOpeningSection.contains("answer_permission"))
    }

    @Test func careStateIsTheMostImportantThingThatIsTrue() {
        func state(isWatching: Bool = true, isNapping: Bool = false, isOnBreak: Bool = false, hasSteppedAway: Bool = false, tiredSignCount: Int = 0, isDistractionInFront: Bool = false, isInDeepFocus: Bool = false, idleSeconds: TimeInterval = 2) -> TrollCareState {
            TrollCareState.derive(isWatching: isWatching, isNapping: isNapping, isOnBreak: isOnBreak, hasSteppedAway: hasSteppedAway, tiredSignCount: tiredSignCount, isDistractionInFront: isDistractionInFront, isInDeepFocus: isInDeepFocus, idleSeconds: idleSeconds)
        }
        #expect(state() == .working)
        #expect(state(idleSeconds: 90) == .idle)
        #expect(state(isInDeepFocus: true) == .deepFocus)
        #expect(state(isDistractionInFront: true, isInDeepFocus: true) == .distracted)
        #expect(state(tiredSignCount: 1, isInDeepFocus: true) == .deepFocus)
        #expect(state(tiredSignCount: 2, isDistractionInFront: true) == .tired)
        #expect(state(hasSteppedAway: true, tiredSignCount: 3) == .away)
        #expect(state(isOnBreak: true, hasSteppedAway: true) == .onBreak)
        #expect(state(isNapping: true, isOnBreak: true) == .napping)
        #expect(state(isWatching: false, isNapping: true) == .notWatching)
        #expect(Set(TrollCareState.allCases.map(\.title)).count == TrollCareState.allCases.count)
    }

    @Test func careStateChangesOnlyAfterItLastedTenSeconds() {
        var stateTracker = TrollCareStateTracker()
        #expect(stateTracker.update(.working, at: startDate) == nil)
        #expect(stateTracker.update(.working, at: startDate.addingTimeInterval(5)) == nil)
        let firstChange = stateTracker.update(.working, at: startDate.addingTimeInterval(10))
        #expect(firstChange?.from == .notWatching && firstChange?.to == .working)
        // A 5-second pause is not "idle".
        #expect(stateTracker.update(.idle, at: startDate.addingTimeInterval(60)) == nil)
        #expect(stateTracker.update(.working, at: startDate.addingTimeInterval(65)) == nil)
        #expect(stateTracker.update(.idle, at: startDate.addingTimeInterval(70)) == nil)
        #expect(stateTracker.update(.idle, at: startDate.addingTimeInterval(75)) == nil)
        #expect(stateTracker.state == .working)
        let secondChange = stateTracker.update(.idle, at: startDate.addingTimeInterval(80))
        #expect(secondChange?.from == .working && secondChange?.to == .idle)
        // "Since" is when it began, not when it was confirmed.
        #expect(stateTracker.minutesInState(at: startDate.addingTimeInterval(70 + 180)) == 3)
    }

    // MARK: - Side bar: the key points

    @Test func breakRingCountsDownAndTurnsToSoonAndNow() {
        let limitDate = startDate.addingTimeInterval(30 * 60)
        let atSeventeen = TrollKeyPoints.breakTimer(sittingSeconds: 17 * 60, sittingLimitMinutes: 30, nextBreakReminderDate: limitDate, isPaused: false, now: startDate.addingTimeInterval(17 * 60))
        #expect(atSeventeen.label == "13m" && atSeventeen.level == .good)
        #expect(abs(atSeventeen.progress - 17.0 / 30.0) < 0.0001)
        #expect(atSeventeen.detailLines == ["At the desk 17 min · break every 30 min"])
        // 2 min 30 s left reads "3m" (never "0m" while there is time) and is "soon".
        let nearTheEnd = TrollKeyPoints.breakTimer(sittingSeconds: 27.5 * 60, sittingLimitMinutes: 30, nextBreakReminderDate: limitDate, isPaused: false, now: startDate.addingTimeInterval(27.5 * 60))
        #expect(nearTheEnd.label == "3m" && nearTheEnd.level == .warning)
        let overdue = TrollKeyPoints.breakTimer(sittingSeconds: 31 * 60, sittingLimitMinutes: 30, nextBreakReminderDate: limitDate, isPaused: false, now: startDate.addingTimeInterval(31 * 60))
        #expect(overdue.label == "now" && overdue.progress == 1 && overdue.level == .warning)
        let paused = TrollKeyPoints.breakTimer(sittingSeconds: 600, sittingLimitMinutes: 30, nextBreakReminderDate: nil, isPaused: true, now: startDate)
        #expect(paused.label == "paused" && paused.level == .unknown && paused.progress == 0)
        let noQuestionComing = TrollKeyPoints.breakTimer(sittingSeconds: 600, sittingLimitMinutes: 30, nextBreakReminderDate: nil, isPaused: false, now: startDate)
        #expect(noQuestionComing.label == "—" && noQuestionComing.level == .unknown)
    }

    @Test func focusAndEyeRingsShowOnlyWhatIsMeasured() {
        let focusPoint = TrollKeyPoints.focus(combinedScore: 78, cameraScore: nil, keyboardScore: 100, mouseScore: 40, windowScore: 100, careStateTitle: "Deep focus")
        #expect(focusPoint.label == "78" && focusPoint.progress == 0.78 && focusPoint.level == .good)
        // The camera is off: no number is invented for the eyes.
        #expect(focusPoint.detailLines == ["Right now: Deep focus", "Eyes — · Keyboard 100 · Mouse 40 · Window 100"])
        #expect(TrollKeyPoints.focus(combinedScore: 55, cameraScore: 60, keyboardScore: 0, mouseScore: 0, windowScore: 100, careStateTitle: "Idle").level == .warning)
        #expect(TrollKeyPoints.focus(combinedScore: 20, cameraScore: 10, keyboardScore: 0, mouseScore: 0, windowScore: 0, careStateTitle: "Distracted").level == .critical)

        let eyesAtTwelve = TrollKeyPoints.eyeRest(screenGazeMinutes: 12, eyeRestMinutes: 20, isWatching: true)
        #expect(eyesAtTwelve.label == "8m" && eyesAtTwelve.progress == 0.6 && eyesAtTwelve.level == .good)
        #expect(TrollKeyPoints.eyeRest(screenGazeMinutes: 18, eyeRestMinutes: 20, isWatching: true).level == .warning)
        #expect(TrollKeyPoints.eyeRest(screenGazeMinutes: 21, eyeRestMinutes: 20, isWatching: true).label == "now")
        let cameraOff = TrollKeyPoints.eyeRest(screenGazeMinutes: 0, eyeRestMinutes: 20, isWatching: false)
        #expect(cameraOff.label == "—" && cameraOff.level == .unknown && cameraOff.progress == 0)
    }

    @Test func plusMinutesMovesTheBreakQuestionWithoutCountingAsIgnored() {
        var wellbeingCoach = coachWithout([.eyeRest])
        _ = wellbeingCoach.ingest(sample(minute: 0))
        // At minute 20 the question is due at 30: "+15 min" → 45.
        wellbeingCoach.postponeBreakQuestion(byMinutes: 15, at: startDate.addingTimeInterval(20 * 60))
        #expect(wellbeingCoach.nextSittingReminderDate() == startDate.addingTimeInterval(45 * 60))
        #expect(wellbeingCoach.ingest(sample(minute: 30)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 44.9)).isEmpty)
        #expect(wellbeingCoach.ingest(sample(minute: 45)) == [.careReminderDue(.sittingTooLong(minutes: 45))])
        #expect(wellbeingCoach.ignoredRemindersInARow == 0)
        // Pressed when the question was already overdue: counted from now.
        var lateCoach = coachWithout([.eyeRest])
        _ = lateCoach.ingest(sample(minute: 0, canInterruptNow: false))
        lateCoach.postponeBreakQuestion(byMinutes: 5, at: startDate.addingTimeInterval(40 * 60))
        #expect(lateCoach.nextSittingReminderDate() == startDate.addingTimeInterval(45 * 60))
    }

    @Test func sideBarShowsWhileTheTrollCareWindowIsHidden() {
        func isVisible(isTrollCareOn: Bool = true, isSideBarSwitchedOn: Bool = true, isScreenLocked: Bool = false, isTrollCareWindowInView: Bool = false) -> Bool {
            TrollEdgeBarVisibility.isVisible(isTrollCareOn: isTrollCareOn, isSideBarSwitchedOn: isSideBarSwitchedOn, isScreenLocked: isScreenLocked, isTrollCareWindowInView: isTrollCareWindowInView)
        }
        // Window closed or minimised: the bar is there.
        #expect(isVisible())
        // Window on screen: the bar steps aside.
        #expect(!isVisible(isTrollCareWindowInView: true))
        #expect(!isVisible(isSideBarSwitchedOn: false))
        #expect(!isVisible(isTrollCareOn: false))
        #expect(!isVisible(isScreenLocked: true))
    }

    // MARK: - Behaviour patterns (TrollBehaviourPatterns.swift)

    /// Visits like the monitor records them (one sample every 5 s), from a list of (app, title, seconds).
    private func visits(_ plan: [(application: String, title: String, seconds: Double)], startingAt firstDate: Date) -> [TrollAppTimeTracker.Visit] {
        var appTimeTracker = TrollAppTimeTracker()
        var sampleDate = firstDate
        for planned in plan {
            let visitEndDate = sampleDate.addingTimeInterval(planned.seconds)
            while sampleDate < visitEndDate {
                appTimeTracker.record(applicationName: planned.application, windowTitle: planned.title, at: sampleDate)
                sampleDate = sampleDate.addingTimeInterval(5)
            }
        }
        return appTimeTracker.visits
    }

    @Test func twoWindowsBackAndForthAreOneSessionManyWindowsAreScattered() {
        let now = startDate.addingTimeInterval(10 * 60)
        // Editor and docs, back and forth every 30 s for 10 minutes.
        var pairPlan: [(application: String, title: String, seconds: Double)] = []
        for _ in 0..<10 { pairPlan += [("Code", "main.swift", 30), ("Google Chrome", "SwiftUI docs", 30)] }
        let pairSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: visits(pairPlan, startingAt: startDate), now: now)
        #expect(pairSwitching.switches == 19)
        #expect(pairSwitching.topPairShare == 1)
        #expect(pairSwitching.sessionApplicationNames == ["Code", "Google Chrome"])
        #expect(pairSwitching.scatteredDegree == 0)

        // Eight different places, a new one every 15 s.
        var scatteredPlan: [(application: String, title: String, seconds: Double)] = []
        let places = [("Safari", "News"), ("WhatsApp", "Chat"), ("Google Chrome", "YouTube"), ("Mail", "Inbox"), ("Finder", "Downloads"), ("Notes", "List"), ("Music", "Song"), ("Code", "app.swift")]
        for round in 0..<5 { for place in places { scatteredPlan.append((place.0, place.1 + " \(round)", 15)) } }
        let scatteredSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: visits(scatteredPlan, startingAt: startDate), now: now)
        #expect(scatteredSwitching.distinctPlaces == 40)
        // 39 switches in 10 minutes (3.9 a minute, just under "fully fast"), no pair that belongs together.
        #expect(scatteredSwitching.scatteredDegree > 0.95)
        #expect(scatteredSwitching.messagingChecks == 5)
        #expect(scatteredSwitching.scatteredDegree >= TrollWindowSwitchingAnalyzer.scatteredFromDegree)

        // Fast back and forth between two windows with a few side trips: still one session, not scattered.
        var busyPairPlan: [(application: String, title: String, seconds: Double)] = []
        for sideTrip in 0..<5 {
            for _ in 0..<3 { busyPairPlan += [("Code", "main.swift", 15), ("Google Chrome", "API reference", 15)] }
            busyPairPlan.append(("Finder", "Folder \(sideTrip)", 15))
        }
        let busyPairSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: visits(busyPairPlan, startingAt: startDate.addingTimeInterval(75)), now: now)
        #expect(busyPairSwitching.switchesPerMinute >= 3 && busyPairSwitching.distinctPlaces >= 7)
        #expect(busyPairSwitching.scatteredDegree < 0.1)

        // One window all along: nothing to report.
        let calmSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: visits([("Code", "main.swift", 600)], startingAt: startDate), now: now)
        #expect(calmSwitching.switches == 0 && calmSwitching.scatteredDegree == 0)
        #expect(calmSwitching.sessionApplicationNames == ["Code"])
        #expect(TrollWindowSwitchingAnalyzer.analyze(visits: [], now: now) == .none)
    }

    @Test func stuckIsSearchingAndGoingBackAndForthOrCorrectingMore() {
        let now = startDate.addingTimeInterval(10 * 60)
        var stuckPlan: [(application: String, title: String, seconds: Double)] = []
        for attempt in 0..<5 {
            stuckPlan += [("Code", "build.swift", 60), ("Google Chrome", "swift error cannot find type \(attempt) - Google Search", 60)]
        }
        let stuckSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: visits(stuckPlan, startingAt: startDate), now: now)
        #expect(stuckSwitching.helpVisits == 5)
        let stuckDegree = TrollStuckEstimator.degree(switching: stuckSwitching, correctionRatio: nil, isAtTheDesk: true)
        #expect(stuckDegree >= TrollStuckEstimator.stuckFromDegree)
        // Reading one tutorial after another (no back and forth, no corrections) is learning, not stuck.
        var readingPlan: [(application: String, title: String, seconds: Double)] = []
        for tutorial in 0..<6 { readingPlan.append(("Google Chrome", "How to use SwiftUI \(tutorial)", 90)) }
        let readingSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: visits(readingPlan, startingAt: startDate.addingTimeInterval(60)), now: now)
        #expect(readingSwitching.helpVisits == 6)
        #expect(TrollStuckEstimator.degree(switching: readingSwitching, correctionRatio: nil, isAtTheDesk: true) == 0)
        // Away from the desk: nobody is stuck at it.
        #expect(TrollStuckEstimator.degree(switching: stuckSwitching, correctionRatio: nil, isAtTheDesk: false) == 0)
        // Writing in one window: not stuck, even with many corrections.
        let writingSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: visits([("Pages", "Essay", 600)], startingAt: startDate), now: now)
        #expect(TrollStuckEstimator.degree(switching: writingSwitching, correctionRatio: 2.5, isAtTheDesk: true) == 0)
        // Going back and forth AND correcting twice as much as usual: stuck without any search.
        var debuggingPlan: [(application: String, title: String, seconds: Double)] = []
        for _ in 0..<10 { debuggingPlan += [("Code", "parser.swift", 25), ("Terminal", "zsh", 25)] }
        let debuggingSwitching = TrollWindowSwitchingAnalyzer.analyze(visits: visits(debuggingPlan, startingAt: startDate.addingTimeInterval(100)), now: now)
        #expect(TrollStuckEstimator.degree(switching: debuggingSwitching, correctionRatio: 2.0, isAtTheDesk: true) >= TrollStuckEstimator.stuckFromDegree)
        #expect(TrollStuckEstimator.degree(switching: debuggingSwitching, correctionRatio: 1.0, isAtTheDesk: true) == 0)
    }

    @Test func dayRhythmLearnsWhenTheUserUsuallyStopsWithinHealthyBounds() {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        var dayRhythm = TrollDayRhythm()
        func day(_ dayNumber: Int, hour: Int, minute: Int) -> Date { utcDate(day: dayNumber, hour: hour, minute: minute) }
        // Not known yet: late night from 22:00.
        #expect(dayRhythm.lateNightStartMinute(now: day(16, hour: 12, minute: 0), calendar: utcCalendar) == 22 * 60)
        // Three full days 09:00 → 21:30.
        for dayNumber in 12...14 {
            dayRhythm.recordActivity(at: day(dayNumber, hour: 9, minute: 0), seconds: 0, calendar: utcCalendar)
            dayRhythm.recordActivity(at: day(dayNumber, hour: 21, minute: 30), seconds: 3 * 3600, calendar: utcCalendar)
        }
        #expect(dayRhythm.usualFirstActiveMinute(now: day(16, hour: 12, minute: 0), calendar: utcCalendar) == 9 * 60)
        #expect(dayRhythm.usualLastActiveMinute(now: day(16, hour: 12, minute: 0), calendar: utcCalendar) == 21 * 60 + 30)
        #expect(dayRhythm.lateNightStartMinute(now: day(16, hour: 12, minute: 0), calendar: utcCalendar) == 21 * 60)
        // A night owl working past midnight (00:45 belongs to the evening before): still from 23:00, never later.
        var nightOwlRhythm = TrollDayRhythm()
        for dayNumber in 12...14 {
            nightOwlRhythm.recordActivity(at: day(dayNumber, hour: 11, minute: 0), seconds: 3 * 3600, calendar: utcCalendar)
            nightOwlRhythm.recordActivity(at: day(dayNumber + 1, hour: 0, minute: 45), seconds: 0, calendar: utcCalendar)
        }
        #expect(nightOwlRhythm.usualLastActiveMinute(now: day(16, hour: 12, minute: 0), calendar: utcCalendar) == 24 * 60 + 45)
        #expect(nightOwlRhythm.lateNightStartMinute(now: day(16, hour: 12, minute: 0), calendar: utcCalendar) == 23 * 60)
        #expect(TrollDayRhythm.clockText(minute: 24 * 60 + 45) == "00:45")
        // A day with five minutes at the Mac says nothing about bedtime.
        var shortDaysRhythm = TrollDayRhythm()
        for dayNumber in 12...14 {
            shortDaysRhythm.recordActivity(at: day(dayNumber, hour: 10, minute: 0), seconds: 300, calendar: utcCalendar)
        }
        #expect(shortDaysRhythm.usualLastActiveMinute(now: day(16, hour: 12, minute: 0), calendar: utcCalendar) == nil)
        let savedRhythm = try? JSONDecoder().decode(TrollDayRhythm.self, from: (try? JSONEncoder().encode(dayRhythm)) ?? Data())
        #expect(savedRhythm == dayRhythm)
    }

    @Test func soundLabelsBecomeKindsOnlyWhenTheClassifierIsSure() {
        #expect(TrollSoundKind.bestKind(fromClassifications: [("speech", 0.92), ("music", 0.4)])?.kind == .talking)
        #expect(TrollSoundKind.bestKind(fromClassifications: [("speech", 0.45), ("humming", 0.55)])?.kind == .singing)
        #expect(TrollSoundKind.bestKind(fromClassifications: [("speech", 0.4), ("cough", 0.5)]) == nil)
        #expect(TrollSoundKind.bestKind(fromClassifications: [("dog", 0.99)]) == nil)
        #expect(TrollSoundKind.bestKind(fromClassifications: [("chewing", 0.7), ("laughter", 0.8)])?.kind == .laughing)
        // Every label used here exists in macOS's classifier (checked on this Mac: 303 labels, no "yawn").
        #expect(!TrollSoundKind.labelGroups.flatMap(\.labels).contains("yawn"))
        #expect(Set(TrollSoundKind.labelGroups.map(\.kind)) == Set(TrollSoundKind.allCases))
    }

    @Test func soundsTellTalkingInTheRoomEatingCoughingAndAwake() {
        var soundTimeline = TrollSoundTimeline(secondsPerMoment: 0.75)
        var momentDate = startDate
        func hear(_ kind: TrollSoundKind, seconds: Double) {
            for _ in 0..<Int(seconds / 0.75) { soundTimeline.record(kind, at: momentDate); momentDate = momentDate.addingTimeInterval(0.75) }
        }
        hear(.talking, seconds: 30)
        var soundSignals = TrollSoundSignals.read(soundTimeline, now: momentDate, isTalkingWithTroll: false)
        #expect(soundSignals.isConversationInTheRoom && soundSignals.isAudiblyAwake)
        #expect(soundSignals.currentKind == .talking)
        // The same voice while the user talks with Troll is not "someone in the room".
        #expect(!TrollSoundSignals.read(soundTimeline, now: momentDate, isTalkingWithTroll: true).isConversationInTheRoom)
        // A minute later, quiet: no conversation, not audibly awake.
        hear(.quiet, seconds: 60)
        soundSignals = TrollSoundSignals.read(soundTimeline, now: momentDate, isTalkingWithTroll: false)
        #expect(!soundSignals.isConversationInTheRoom && !soundSignals.isAudiblyAwake)
        #expect(soundSignals.currentKind == nil)
        // Three coughs a few seconds apart are three coughs, not one long one.
        for _ in 0..<3 { hear(.coughing, seconds: 1.5); hear(.quiet, seconds: 5) }
        #expect(TrollSoundSignals.read(soundTimeline, now: momentDate, isTalkingWithTroll: false).coughsInHalfAnHour == 3)
        hear(.eating, seconds: 25)
        #expect(TrollSoundSignals.read(soundTimeline, now: momentDate, isTalkingWithTroll: false).isEating)
        hear(.singing, seconds: 10)
        let singingSignals = TrollSoundSignals.read(soundTimeline, now: momentDate, isTalkingWithTroll: false)
        #expect(singingSignals.isSinging && singingSignals.isAudiblyAwake)
        // The lanes (newest on the right): talking 2 minutes ago, singing now.
        let lanes = soundTimeline.lanes(now: momentDate, minutes: 5, columns: 10)
        #expect(lanes[.singing]?.last ?? 0 > 0)
        #expect(lanes[.talking]?.lastIndex(where: { $0 > 0 }) == 6)
        #expect(lanes[.talking]?.last == 0)
        #expect(lanes[.quiet] == nil)
        #expect((lanes.values.flatMap { $0 }.max() ?? 0) <= 1)
    }

    // MARK: - Corrections, coming back, the new questions (2026-11-16 log)

    @Test func impossibleEyeReadingsAreNeitherJudgedNorLearned() {
        // The log: the open level became 1.179 (an eye taller than wide) and normal eyes at 0.29 read as closed.
        var attentionAnalyzer = TrollAttentionAnalyzer()
        var frameDate = startDate
        for _ in 0..<40 {
            _ = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 1.179))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(attentionAnalyzer.openEyeLevel == nil)
        for _ in 0..<40 {
            _ = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 0.30))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(attentionAnalyzer.openEyeLevel == 0.30)
        // A wild reading in the middle neither closes the eyes nor moves the level.
        let wildResult = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 1.4))
        #expect(wildResult.areEyesOpen && wildResult.eyesClosedSeconds == 0)
    }

    @Test func aMouthOpenWhileTalkingIsNotAYawn() {
        var attentionAnalyzer = TrollAttentionAnalyzer()
        var frameDate = startDate
        func frame(mouthOpenness: Double, isUserSpeaking: Bool) -> TrollAttentionResult {
            var faceReading = openFace(at: frameDate, eyeOpenness: 0.30)
            faceReading.mouthOpenness = mouthOpenness
            faceReading.isUserSpeaking = isUserSpeaking
            frameDate = frameDate.addingTimeInterval(0.125)
            return attentionAnalyzer.analyze(faceReading)
        }
        // 3 s of a wide mouth while the user talks (the log: "yawns" at 0.50–0.62 during a conversation).
        let whileTalking = (0..<24).map { _ in frame(mouthOpenness: 0.6, isUserSpeaking: true) }
        #expect(!whileTalking.contains { $0.newlyDetectedYawn })
        // The same mouth in silence: a yawn.
        let inSilence = (0..<24).map { _ in frame(mouthOpenness: 0.6, isUserSpeaking: false) }
        #expect(inSilence.filter(\.newlyDetectedYawn).count == 1)
    }

    @Test func iWasOnMyPhoneTeachesTheEyesAndDropsTheTiredSigns() {
        var attentionAnalyzer = TrollAttentionAnalyzer()
        var frameDate = startDate
        for _ in 0..<40 {
            _ = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 0.45))
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        // Eyes lowered to a phone, head barely tilted: 0.22 reads as closed (line 0.27) — 4 s → "drowsy".
        var reachedLevels: [TrollDrowsinessLevel] = []
        for _ in 0..<32 {
            if let reachedLevel = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 0.22)).newlyReachedDrowsiness { reachedLevels.append(reachedLevel) }
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(reachedLevels == [.drowsy])
        // "I wasn't sleeping, I was on my phone."
        let learnedOpenness = attentionAnalyzer.learnFromAwakeCorrection(at: frameDate)
        #expect(learnedOpenness == 0.22)
        #expect(abs((attentionAnalyzer.closedBelowOpenness ?? 0) - 0.45 * 0.45) < 0.0001)
        // The same phone look again: open now.
        let againOnThePhone = (0..<40).map { _ -> TrollAttentionResult in
            let attentionResult = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 0.22))
            frameDate = frameDate.addingTimeInterval(0.125)
            return attentionResult
        }
        #expect(againOnThePhone.allSatisfy { $0.areEyesOpen && $0.newlyReachedDrowsiness == nil })
        // Really closed eyes are still seen.
        var closedLevels: [TrollDrowsinessLevel] = []
        for _ in 0..<27 {
            if let reachedLevel = attentionAnalyzer.analyze(openFace(at: frameDate, eyeOpenness: 0.12)).newlyReachedDrowsiness { closedLevels.append(reachedLevel) }
            frameDate = frameDate.addingTimeInterval(0.125)
        }
        #expect(closedLevels == [.drowsy])

        // The coach: the wrong signs are gone, no tired question for 20 minutes.
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        _ = wellbeingCoach.ingest(scenarioSample(minute: 0))
        _ = wellbeingCoach.ingest(scenarioSample(minute: 1, newDrowsinessLevels: [.drowsy]))
        wellbeingCoach.forgetTiredSigns(at: startDate.addingTimeInterval(90))
        #expect(wellbeingCoach.drowsyEpisodeCount(at: startDate.addingTimeInterval(90)) == 0)
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 3, newDrowsinessLevels: [.drowsy])).isEmpty)
        #expect(wellbeingCoach.ingest(scenarioSample(minute: 4, newDrowsinessLevels: [.drowsy])).isEmpty)
    }

    @Test func whatTheUserSaysBecomesALessonInPlainWords() {
        #expect(TrollCareFeedback.lessonText(correction: .onPhone, activity: .none, timing: nil, note: "I was looking at my phone", timeText: "10:03") == "You told Troll (10:03): on the phone, not asleep — “I was looking at my phone”.")
        #expect(TrollCareFeedback.lessonText(correction: .none, activity: .meal, timing: .leavingNow, note: "", timeText: "12:31") == "You told Troll (12:31): going for meal.")
        #expect(TrollCareFeedback.lessonText(correction: .none, activity: .rest, timing: .justFinished, note: " ", timeText: "15:00") == "You told Troll (15:00): just back from a break.")
        #expect(TrollCareFeedback.lessonText(correction: .none, activity: .none, timing: nil, note: "hello", timeText: "09:00") == nil)
        #expect(TrollCareCorrection(rawValue: "not_sleeping") == .notSleeping)
        #expect(TrollCareActivity(rawValue: "break") == .rest)
        #expect(TrollReturnSentences.mealQuestion(meal: .lunch, replyInIndonesian: false) == "Welcome back, sir. Were you having lunch?")
        #expect(TrollReturnSentences.backFromSentence(activity: .meeting, replyInIndonesian: false) == "Welcome back from your meeting, sir.")
    }

    @Test func eatingAtTheDeskCountsAsTheMealAndAWrongMealBreakIsForgotten() {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        var mealTracker = TrollMealTracker()
        #expect(mealTracker.recordMealEatenAtTheDesk(at: utcDate(day: 16, hour: 12, minute: 40), calendar: utcCalendar) == .lunch)
        // Chewing again a minute later is the same lunch.
        #expect(mealTracker.recordMealEatenAtTheDesk(at: utcDate(day: 16, hour: 12, minute: 41), calendar: utcCalendar) == nil)
        #expect(mealTracker.dueMeal(now: utcDate(day: 16, hour: 13, minute: 20), sittingMinutes: 90, calendar: utcCalendar) == nil)
        // Chewing at 16:00 is a snack, not a meal.
        #expect(mealTracker.recordMealEatenAtTheDesk(at: utcDate(day: 16, hour: 16, minute: 0), calendar: utcCalendar) == nil)
        // A 30-minute break at 12:10 that the user says was not lunch no longer teaches the lunch time.
        var learningTracker = TrollMealTracker()
        learningTracker.recordBreak(startDate: utcDate(day: 16, hour: 12, minute: 10), minutes: 30, calendar: utcCalendar)
        #expect(learningTracker.mealBreakStartDates.count == 1)
        learningTracker.forgetMealBreak(startingNear: utcDate(day: 16, hour: 12, minute: 10).addingTimeInterval(30))
        #expect(learningTracker.mealBreakStartDates.isEmpty)
    }

    @Test func stuckScatteredAndOffScreenQuestionsComeOnceAndCanBeMuted() {
        // Stuck for 4 minutes → "want me to help?"; "no" → an hour of quiet.
        var stuckCoach = coachWithout([.sittingBreak, .eyeRest])
        let stuckEvents = runCoach(&stuckCoach, fromMinute: 0, throughMinute: 6) { minute in
            var stuckSample = scenarioSample(minute: minute)
            stuckSample.stuckDegree = minute >= 1 ? 0.8 : 0
            return stuckSample
        }
        #expect(stuckEvents.map(\.event) == [.careReminderDue(.stuck)])
        #expect(stuckEvents.first?.minute == 5)
        stuckCoach.finishCheck()
        stuckCoach.muteStuckOffers(at: startDate.addingTimeInterval(5 * 60))
        let afterNo = runCoach(&stuckCoach, fromMinute: 6, throughMinute: 60) { minute in
            var stuckSample = scenarioSample(minute: minute)
            stuckSample.stuckDegree = 0.8
            return stuckSample
        }
        #expect(afterNo.isEmpty)

        // Scattered for 5 minutes → one question about it.
        var scatteredCoach = coachWithout([.sittingBreak, .eyeRest])
        let scatteredEvents = runCoach(&scatteredCoach, fromMinute: 0, throughMinute: 7) { minute in
            var scatteredSample = scenarioSample(minute: minute)
            scatteredSample.scatteredDegree = minute >= 1 ? 0.9 : 0
            scatteredSample.switchesInTenMinutes = 38
            scatteredSample.placesInTenMinutes = 12
            return scatteredSample
        }
        #expect(scatteredEvents.map(\.event) == [.careReminderDue(.scattered(switches: 38, places: 12))])
        #expect(scatteredEvents.first?.minute == 6)

        // Looking away from the screen with still hands for 5 minutes → "on your phone?"
        var awayCoach = coachWithout([.sittingBreak, .eyeRest])
        let awayEvents = runCoach(&awayCoach, fromMinute: 0, throughMinute: 7) { minute in
            var awaySample = sample(minute: minute, idleSeconds: minute >= 1 ? 40 : 2, isFaceVisible: true)
            awaySample.isLookingAwayFromScreen = minute >= 1
            return awaySample
        }
        #expect(awayEvents.map(\.event) == [.careReminderDue(.awayFromScreen(minutes: 5))])
        // Typing while looking down is work: never asked.
        var typingCoach = coachWithout([.sittingBreak, .eyeRest])
        let typingEvents = runCoach(&typingCoach, fromMinute: 0, throughMinute: 10) { minute in
            var typingSample = sample(minute: minute, idleSeconds: 2, isFaceVisible: true)
            typingSample.isLookingAwayFromScreen = true
            return typingSample
        }
        #expect(typingEvents.isEmpty)
        #expect(TrollCareScenario.scenario(for: .awayFromScreen(minutes: 5)) == .phone)
        #expect(TrollCareScenario.scenario(for: .scattered(switches: 1, places: 1)) == .distracted)
    }

    @Test func coughingIsNoticedSilentlyThenSaidAndLateNightFollowsTheUsersRhythm() {
        var wellbeingCoach = coachWithout([.sittingBreak, .eyeRest])
        let coughEvents = runCoach(&wellbeingCoach, fromMinute: 0, throughMinute: 5) { minute in
            var coughSample = scenarioSample(minute: minute)
            coughSample.coughsInHalfAnHour = minute >= 1 ? 7 : 2
            return coughSample
        }
        #expect(coughEvents.map(\.event) == [.careNoticeDue(.coughing), .careNudgeDue(.coughing)])
        #expect(TrollCareMessageWriter.nudgeSentence(for: .coughing, replyInIndonesian: false) == "Sir, you've been coughing quite a bit. A glass of water might help.")

        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        let at2130 = utcDate(day: 16, hour: 21, minute: 30)
        let tired = TrollCareReason.lookingTired(eyeClosures: 2, yawns: 0)
        // Default: 21:30 is not late yet; for a user who usually stops at 21:30 late night starts at 21:00.
        #expect(TrollCarePolicy.reasonConsideringTheTime(tired, now: at2130, upcomingEventCount: 0, lastLateNightSuggestionDate: nil, calendar: utcCalendar) == tired)
        #expect(TrollCarePolicy.reasonConsideringTheTime(tired, now: at2130, upcomingEventCount: 0, lastLateNightSuggestionDate: nil, calendar: utcCalendar, lateNightStartMinute: 21 * 60) == .lateNightStop(sawTiredness: true))
        var lateSettings = TrollWellbeingSettings()
        lateSettings.lateNightStartMinute = 21 * 60
        #expect(TrollCareScenario.lateNight.ruleText(settings: lateSettings, napMinutes: 5).hasPrefix("After 21:00"))
    }

    @Test func statusKnowsTalkingStuckReadingAndOffScreen() {
        func state(conversation: Bool = false, stuck: Bool = false, idleSeconds: TimeInterval = 90, faceTowardScreen: Bool? = nil, tiredSigns: Int = 0) -> TrollCareState {
            TrollCareState.derive(isWatching: true, isNapping: false, isOnBreak: false, hasSteppedAway: false, tiredSignCount: tiredSigns, isDistractionInFront: false, isInDeepFocus: false, idleSeconds: idleSeconds, isConversationInTheRoom: conversation, isStuck: stuck, isFaceTowardScreen: faceTowardScreen)
        }
        #expect(state(conversation: true, tiredSigns: 3) == .talking)
        #expect(state(stuck: true, idleSeconds: 2) == .stuck)
        #expect(state(faceTowardScreen: true) == .reading)
        #expect(state(faceTowardScreen: false) == .offScreen)
        #expect(state() == .idle)
        #expect(state(idleSeconds: 2, faceTowardScreen: false) == .working)
    }

    @Test func everyBrainGetsTheSameCarePrinciples() {
        let forTheVoiceModel = TrollCareMind.principles(statusToolName: "check_on_user")
        let forTheAgent = TrollCareMind.principles(statusToolName: "care_status")
        #expect(forTheVoiceModel.replacingOccurrences(of: "check_on_user", with: "care_status") == forTheAgent)
        #expect(forTheVoiceModel.contains("call care_feedback"))
        #expect(forTheVoiceModel.contains("I wasn't sleeping, I was on my phone"))
    }
}
