//
//  TrollCareIntents.swift
//  leanring-buddy
//
//  Troll Care through Siri — things Siri cannot know by itself:
//  "How am I doing in Troll?" (today's facts from the care log) and
//  "Pause / Resume Troll break reminders" (the same switch as the pause
//  button in the Troll Care window). They run inside Troll, so Troll must
//  be running (Siri cannot launch the Xcode Debug build: permErr -54).
//  The phrases are registered in TrollAppShortcuts (AskTrollIntent.swift).
//

import AppIntents

struct TrollCareStatusIntent: AppIntent {
    static let title: LocalizedStringResource = "How am I doing"
    static let description = IntentDescription("Troll Care's status right now and today's breaks and tired signs.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let careSummary = TrollWellbeingMonitor.shared.shortSummaryForSiri()
        print("🗣️ Siri asked how the user is doing → \(careSummary)")
        return .result(dialog: "\(careSummary)")
    }
}

struct PauseTrollBreakRemindersIntent: AppIntent {
    static let title: LocalizedStringResource = "Pause break reminders"
    static let description = IntentDescription("Stops Troll Care's sitting reminders until you resume them. Tired and late-night checks continue.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let wellbeingMonitor = TrollWellbeingMonitor.shared
        guard !wellbeingMonitor.isBreakReminderPaused else {
            return .result(dialog: "Break reminders are already paused.")
        }
        wellbeingMonitor.setBreakReminderPaused(true)
        print("🗣️ Siri paused the break reminders")
        return .result(dialog: "Break reminders paused. Say resume Troll break reminders to turn them back on.")
    }
}

struct ResumeTrollBreakRemindersIntent: AppIntent {
    static let title: LocalizedStringResource = "Resume break reminders"
    static let description = IntentDescription("Turns Troll Care's sitting reminders back on.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let wellbeingMonitor = TrollWellbeingMonitor.shared
        guard wellbeingMonitor.isBreakReminderPaused else {
            return .result(dialog: "Break reminders are already on.")
        }
        wellbeingMonitor.setBreakReminderPaused(false)
        print("🗣️ Siri resumed the break reminders")
        return .result(dialog: "Break reminders are back on.")
    }
}
