//
//  AskTrollIntent.swift
//  leanring-buddy
//
//  Siri and the Shortcuts app can give Troll a task: "Hey Siri, ask Troll" →
//  Siri asks "What should Troll do?" → the answer goes to Troll exactly like a
//  push-to-talk request (same agent, same permission question before sending
//  a message to someone). Siri only hands the request over and answers at
//  once; Troll keeps working and reports with its own voice, because a task
//  like sending a WhatsApp message takes longer than Siri waits.
//  Siri's language on this Mac is en-US, so the phrases are English.
//

import AppIntents

struct AskTrollIntent: AppIntent {
    static let title: LocalizedStringResource = "Ask Troll"
    static let description = IntentDescription("Gives Troll a task or a question, as if you had said it to Troll.")
    /// Troll is a menu-bar app: it works in the background, nothing to bring forward.
    static let openAppWhenRun = false

    @Parameter(title: "Request", requestValueDialog: IntentDialog("What should Troll do?"))
    var spokenRequest: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        print("🗣️ Siri request: \(spokenRequest)")
        switch TrollSiriInbox.shared.receive(spokenRequest) {
        case .handedToTroll:
            return .result(dialog: "Okay, Troll is on it.")
        case .waitingForTrollToStart:
            return .result(dialog: "Okay, Troll is starting and will do it.")
        case .ignoredBecauseEmpty:
            return .result(dialog: "Troll didn't get a request.")
        }
    }
}

struct TrollAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskTrollIntent(),
            phrases: [
                "Ask \(.applicationName)",
                "Tell \(.applicationName)",
                "Ask \(.applicationName) to do something"
            ],
            shortTitle: "Ask Troll",
            systemImageName: "bubble.left"
        )
        AppShortcut(
            intent: TrollCareStatusIntent(),
            phrases: [
                "How am I doing in \(.applicationName)",
                "Ask \(.applicationName) how I'm doing",
                "\(.applicationName) status"
            ],
            shortTitle: "How am I doing",
            systemImageName: "heart"
        )
        AppShortcut(
            intent: PauseTrollBreakRemindersIntent(),
            phrases: [
                "Pause \(.applicationName) break reminders",
                "Pause break reminders in \(.applicationName)"
            ],
            shortTitle: "Pause break reminders",
            systemImageName: "pause.circle"
        )
        AppShortcut(
            intent: ResumeTrollBreakRemindersIntent(),
            phrases: [
                "Resume \(.applicationName) break reminders",
                "Resume break reminders in \(.applicationName)"
            ],
            shortTitle: "Resume break reminders",
            systemImageName: "play.circle"
        )
    }
}
