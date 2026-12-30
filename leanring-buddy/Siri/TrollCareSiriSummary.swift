//
//  TrollCareSiriSummary.swift
//  leanring-buddy
//
//  "Hey Siri, how am I doing in Troll?" — the few words Siri says back: the
//  status right now (the panel's line) and today's counts from the care log.
//  Only measured facts, no advice. Pure, unit-tested:
//  leanring-buddyTests/TrollSiriTests.swift (scripts/dev/run_siri_tests.sh).
//

import Foundation

nonisolated enum TrollCareSiriSummary {
    /// - Parameters:
    ///   - statusText: TrollWellbeingMonitor.panelStatusText, e.g. "Sitting 12 min · reminder at 30".
    ///   - todayCounts: today's care log, read with TrollCareDailyRecap.counts.
    static func sentence(
        isTrollCareOn: Bool,
        statusText: String,
        isBreakReminderPaused: Bool,
        todayCounts: TrollCareDailyRecap.Counts
    ) -> String {
        guard isTrollCareOn else { return "Troll Care is turned off." }

        var summaryParts: [String] = []
        let statusSegments = statusText
            .components(separatedBy: " · ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // While paused, "reminder at 30" would be wrong — keep only the first part.
        let statusSegmentsToSay = isBreakReminderPaused ? Array(statusSegments.prefix(1)) : statusSegments
        if !statusSegmentsToSay.isEmpty {
            summaryParts.append(statusSegmentsToSay.joined(separator: ", ") + ".")
        }
        if isBreakReminderPaused {
            summaryParts.append("Break reminders are paused.")
        }

        var todayFacts: [String] = []
        if todayCounts.breaks > 0 {
            todayFacts.append(countText(todayCounts.breaks, "break", "breaks") + " (\(todayCounts.breakMinutes) min)")
        }
        let tiredSignCount = todayCounts.longEyeClosures + todayCounts.timesFellAsleep + todayCounts.yawns + todayCounts.typingFatigueSigns
        if tiredSignCount > 0 {
            todayFacts.append(countText(tiredSignCount, "tired sign", "tired signs"))
        }
        if todayCounts.stretches > 0 {
            todayFacts.append(countText(todayCounts.stretches, "stretch", "stretches"))
        }
        summaryParts.append(todayFacts.isEmpty
            ? "Nothing noted today yet."
            : "Today: " + todayFacts.joined(separator: ", ") + ".")
        return summaryParts.joined(separator: " ")
    }

    private static func countText(_ count: Int, _ singularNoun: String, _ pluralNoun: String) -> String {
        "\(count) \(count == 1 ? singularNoun : pluralNoun)"
    }
}
