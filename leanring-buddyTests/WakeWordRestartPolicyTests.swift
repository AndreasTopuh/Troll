//
//  WakeWordRestartPolicyTests.swift
//  leanring-buddyTests
//
//  WakeWordRestartPolicy (Voice/WakeWordRestartPolicy.swift): a late call
//  from a cancelled recognition task must not restart the "Hi Troll"
//  listener, and a session that fails at once must not spin. Runs without
//  Xcode too: scripts/dev/run_voice_logic_tests.sh
//

import Foundation
import Testing
@testable import leanring_buddy

struct WakeWordRestartPolicyTests {
    private let startDate = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func onlyTheCurrentSessionMayRestartTheListener() {
        #expect(WakeWordRestartPolicy.mayRestart(afterEndOfSession: 5, currentSessionNumber: 5))
        // Session 4 was cancelled when session 5 started; its late "ended" call is ignored.
        #expect(!WakeWordRestartPolicy.mayRestart(afterEndOfSession: 4, currentSessionNumber: 5))
    }

    @Test func theLateCallOfACancelledSessionNoLongerStartsALoop() {
        // Replays troll.log 2026-11-16 15:08:24: the 50-second restart cancels
        // session 1, and session 1's handler reports its end once session 2 runs.
        var currentSessionNumber = 1
        var sessionsStarted = 1
        func restart() { currentSessionNumber += 1; sessionsStarted += 1 }
        restart() // the 50-second timer: session 2
        // Late "ended" calls of the cancelled sessions arrive for 10 seconds (~11 a second).
        for _ in 0..<110 {
            let endedSessionNumber = currentSessionNumber - 1
            if WakeWordRestartPolicy.mayRestart(afterEndOfSession: endedSessionNumber, currentSessionNumber: currentSessionNumber) {
                restart()
            }
        }
        #expect(sessionsStarted == 2)
    }

    @Test func aSessionThatEndsAtOnceWaitsBeforeTheNext() {
        #expect(WakeWordRestartPolicy.secondsToWaitBeforeRestart(sessionStartDate: startDate, now: startDate.addingTimeInterval(50)) == 0)
        #expect(WakeWordRestartPolicy.secondsToWaitBeforeRestart(sessionStartDate: startDate, now: startDate.addingTimeInterval(1)) == 0)
        let waitAfterAQuickFailure = WakeWordRestartPolicy.secondsToWaitBeforeRestart(sessionStartDate: startDate, now: startDate.addingTimeInterval(0.08))
        #expect(abs(waitAfterAQuickFailure - 0.92) < 0.000_1)
        // A clock that jumped back: wait the full second rather than spin.
        #expect(WakeWordRestartPolicy.secondsToWaitBeforeRestart(sessionStartDate: startDate, now: startDate.addingTimeInterval(-5)) == 1)
    }
}
