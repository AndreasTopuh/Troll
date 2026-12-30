//
//  WakeWordRestartPolicy.swift
//  leanring-buddy
//
//  When the "Hi Troll" listener may start its next recognition session —
//  pure and unit-tested (leanring-buddyTests/WakeWordRestartPolicyTests.swift).
//
//  Apple also calls the result handler of a task Troll cancelled itself (with
//  an error), and that call arrives after the next session has started.
//  Measured 2026-11-16 (system log 15:10:00–15:10:10): each late call
//  restarted the new session, whose own late call restarted the next one —
//  109 audio engines and speech connections in 10 seconds, "throwing -10877"
//  twice per new engine in the Xcode console (≈ 20 lines a second), and not
//  one wake word heard. So: only the CURRENT session's end may restart, and a
//  session that ends right after it started waits a second before the next.
//

import Foundation

nonisolated enum WakeWordRestartPolicy {
    /// A session that ended sooner than this after it started waits for the
    /// rest of this time before the next one (no tight loop when the speech
    /// service fails at once).
    static let minimumSecondsBetweenSessionStarts: TimeInterval = 1

    /// Only the end of the session that is current may start a new one; a
    /// late call from an already replaced session must not.
    static func mayRestart(afterEndOfSession endedSessionNumber: Int, currentSessionNumber: Int) -> Bool {
        endedSessionNumber == currentSessionNumber
    }

    /// 0 = restart now; otherwise wait this many seconds first.
    static func secondsToWaitBeforeRestart(sessionStartDate: Date, now: Date) -> TimeInterval {
        let sessionSeconds = max(0, now.timeIntervalSince(sessionStartDate))
        return sessionSeconds >= minimumSecondsBetweenSessionStarts ? 0 : minimumSecondsBetweenSessionStarts - sessionSeconds
    }
}
