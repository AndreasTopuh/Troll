//
//  TrollSiriTests.swift
//  leanring-buddyTests
//
//  TrollSiriInbox (Siri/TrollSiriInbox.swift): a Siri request reaches Troll
//  right away when Troll runs, waits (in order) while Siri is still starting
//  Troll, and an empty request does nothing. Runs without Xcode too:
//  scripts/dev/run_siri_tests.sh
//

import Foundation
import Testing
@testable import leanring_buddy

struct TrollSiriTests {
    @Test func aRequestReachesTrollRightAwayWhenTrollIsRunning() {
        let inbox = TrollSiriInbox()
        var requestsTrollReceived: [String] = []
        inbox.connect { requestsTrollReceived.append($0) }

        #expect(inbox.receive("  send Labu a WhatsApp message: home at 7 \n") == .handedToTroll)
        #expect(requestsTrollReceived == ["send Labu a WhatsApp message: home at 7"])
    }

    @Test func requestsWaitWhileSiriStartsTrollAndRunOnceInOrder() {
        let inbox = TrollSiriInbox()
        #expect(inbox.receive("open WhatsApp") == .waitingForTrollToStart)
        #expect(inbox.receive("what is on my calendar") == .waitingForTrollToStart)

        var requestsTrollReceived: [String] = []
        inbox.connect { requestsTrollReceived.append($0) }
        #expect(requestsTrollReceived == ["open WhatsApp", "what is on my calendar"])

        // Handed over once: a later request does not repeat the earlier ones.
        #expect(inbox.receive("thanks") == .handedToTroll)
        #expect(requestsTrollReceived == ["open WhatsApp", "what is on my calendar", "thanks"])
    }

    @Test func connectingAgainDoesNotRepeatRequestsThatAlreadyRan() {
        let inbox = TrollSiriInbox()
        #expect(inbox.receive("send Labu: on my way") == .waitingForTrollToStart)

        var requestsTrollReceived: [String] = []
        inbox.connect { requestsTrollReceived.append($0) }
        inbox.connect { requestsTrollReceived.append($0) }
        // A message to a person must never be sent twice.
        #expect(requestsTrollReceived == ["send Labu: on my way"])
    }

    @Test func anEmptyRequestDoesNothing() {
        let inbox = TrollSiriInbox()
        var requestsTrollReceived: [String] = []
        inbox.connect { requestsTrollReceived.append($0) }

        #expect(inbox.receive("   \n ") == .ignoredBecauseEmpty)
        #expect(inbox.receive("") == .ignoredBecauseEmpty)
        #expect(requestsTrollReceived.isEmpty)
    }

    // MARK: - "How am I doing in Troll?" (TrollCareSiriSummary)

    @Test func theSummarySaysTheStatusAndTodaysCounts() {
        var todayCounts = TrollCareDailyRecap.Counts()
        todayCounts.breaks = 2
        todayCounts.breakMinutes = 35
        todayCounts.longEyeClosures = 1
        todayCounts.yawns = 2
        todayCounts.stretches = 1
        let summary = TrollCareSiriSummary.sentence(
            isTrollCareOn: true,
            statusText: "Sitting 12 min · reminder at 30",
            isBreakReminderPaused: false,
            todayCounts: todayCounts
        )
        #expect(summary == "Sitting 12 min, reminder at 30. Today: 2 breaks (35 min), 3 tired signs, 1 stretch.")
    }

    @Test func theSummaryCountsFromARealCareLog() {
        // Lines in the format TrollWellbeingMonitor.logCareEvent writes.
        let careLogLines = [
            "2026-11-18T09:00:00+08:00 [care:break_ended] Break over | minutes=12",
            "2026-11-18T10:00:00+08:00 [care:eyes_closed] Eyes closed | level=drowsy seconds=4",
            "2026-11-18T10:05:00+08:00 [care:eyes_closed] Eyes closed | level=microsleep seconds=16",
            "2026-11-18T10:06:00+08:00 [care:asked] Asked: break?"
        ]
        let summary = TrollCareSiriSummary.sentence(
            isTrollCareOn: true,
            statusText: "",
            isBreakReminderPaused: false,
            todayCounts: TrollCareDailyRecap.counts(fromLogLines: careLogLines)
        )
        #expect(summary == "Today: 1 break (12 min), 2 tired signs.")
    }

    @Test func aPausedReminderIsNotAnnouncedAsComing() {
        let summary = TrollCareSiriSummary.sentence(
            isTrollCareOn: true,
            statusText: "Sitting 40 min · reminder at 30",
            isBreakReminderPaused: true,
            todayCounts: TrollCareDailyRecap.Counts()
        )
        #expect(summary == "Sitting 40 min. Break reminders are paused. Nothing noted today yet.")
    }

    @Test func trollCareOffSaysSoAndNothingElse() {
        var todayCounts = TrollCareDailyRecap.Counts()
        todayCounts.breaks = 3
        let summary = TrollCareSiriSummary.sentence(
            isTrollCareOn: false,
            statusText: "Sitting 12 min · reminder at 30",
            isBreakReminderPaused: false,
            todayCounts: todayCounts
        )
        #expect(summary == "Troll Care is turned off.")
    }

    @Test func anEmptyRequestDoesNotWaitForTrollEither() {
        let inbox = TrollSiriInbox()
        #expect(inbox.receive(" ") == .ignoredBecauseEmpty)

        var requestsTrollReceived: [String] = []
        inbox.connect { requestsTrollReceived.append($0) }
        #expect(requestsTrollReceived.isEmpty)
    }
}
