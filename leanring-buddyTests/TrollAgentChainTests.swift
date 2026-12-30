//
//  TrollAgentChainTests.swift
//  leanring-buddyTests
//
//  TrollToolChain (Agent/TrollAgentLogic.swift): how the tool calls of one
//  model turn run — reading tools together, a chain of actions in order,
//  stopping at the first failure, and `finish` waiting until the result of
//  a screen change has been seen. Runs without Xcode too:
//  scripts/dev/run_agent_logic_tests.sh
//

import CoreGraphics
import Foundation
import Testing
@testable import leanring_buddy

struct TrollAgentChainTests {
    private let readOnlyToolNames: Set<String> = ["screenshot", "list_windows", "list_browser_tabs", "read_file", "remember"]
    private let screenChangingToolNames: Set<String> = ["click", "type_text", "press_keys", "set_text_field", "open_app"]

    @Test func turnsThatOnlyReadRunAtOnceAndActionsRunInOrder() {
        let isReadOnly: (String) -> Bool = { readOnlyToolNames.contains($0) }
        #expect(TrollToolChain.plan(toolNames: ["screenshot", "list_windows", "read_file"], isReadOnly: isReadOnly) == .allAtOnce)
        #expect(TrollToolChain.plan(toolNames: ["set_text_field", "press_keys"], isReadOnly: isReadOnly) == .inOrderStoppingAtFirstFailure)
        // One action is enough: a screenshot after a click must see the click.
        #expect(TrollToolChain.plan(toolNames: ["click", "screenshot"], isReadOnly: isReadOnly) == .inOrderStoppingAtFirstFailure)
    }

    @Test func errorsNoesAndCancelsStopAChainButSuccessesDoNot() {
        #expect(TrollToolChain.isFailure(resultText: "Error: nothing matched field \"Message\""))
        #expect(TrollToolChain.isFailure(resultText: "  Error: no screen could be captured."))
        #expect(TrollToolChain.isFailure(resultText: "The user said NO. Do not do it."))
        #expect(TrollToolChain.isFailure(resultText: "The user DENIED this command. Do not run it; find another way or stop and report."))
        #expect(TrollToolChain.isFailure(resultText: "Cancelled by the user."))
        // Tools that report a failure as a sentence, not as "Error: …".
        #expect(TrollToolChain.isFailure(resultText: "Could not open Google Chrome: exit code 1"))
        #expect(TrollToolChain.isFailure(resultText: "No calendar access. Allow Troll in System Settings → Privacy & Security → Calendars."))
        #expect(TrollToolChain.isFailure(resultText: "No reminders access. Allow Troll in System Settings → Privacy & Security → Reminders."))
        // Plain answers that happen to start with "No" are not failures.
        #expect(!TrollToolChain.isFailure(resultText: "No events on Monday, 16 November 2026."))
        #expect(!TrollToolChain.isFailure(resultText: "No timers running."))
        #expect(!TrollToolChain.isFailure(resultText: "Clicked #12 Button \"Send\". List or screenshot again to see the result."))
        #expect(!TrollToolChain.isFailure(resultText: "Filled #21 \"Type a message\" with 14 characters."))
        #expect(!TrollToolChain.isFailure(resultText: "The user said YES. Go ahead."))
        #expect(!TrollToolChain.isFailure(resultText: TrollToolChain.finishMustWaitResultText))
    }

    @Test func aChainRunsOneAfterAnotherInTheModelsOrder() async {
        var events: [String] = []
        // The first call is the slowest: run together, it would end last.
        let delaysInNanoseconds: [UInt64] = [60_000_000, 5_000_000, 20_000_000]
        let outcomes = await TrollToolChain.runInOrderStoppingAtFirstFailure(
            count: 3,
            run: { callIndex in
                events.append("start \(callIndex)")
                try? await Task.sleep(nanoseconds: delaysInNanoseconds[callIndex])
                events.append("end \(callIndex)")
                return "done \(callIndex)"
            },
            isFailure: { $0.hasPrefix("Error") },
            skippedAfterFailure: { skippedIndex, failedIndex in "skipped \(skippedIndex) after \(failedIndex)" }
        )
        #expect(outcomes == ["done 0", "done 1", "done 2"])
        #expect(events == ["start 0", "end 0", "start 1", "end 1", "start 2", "end 2"])
    }

    @Test func theFirstFailureStopsTheRestOfTheChain() async {
        var ranCallIndexes: [Int] = []
        // click → (missed) type_text → press_keys: nothing may be typed or sent.
        let outcomes = await TrollToolChain.runInOrderStoppingAtFirstFailure(
            count: 4,
            run: { callIndex in
                ranCallIndexes.append(callIndex)
                return callIndex == 1 ? "Error: nothing matched field \"Message\"" : "done \(callIndex)"
            },
            isFailure: { TrollToolChain.isFailure(resultText: $0) },
            skippedAfterFailure: { skippedIndex, failedIndex in "skipped \(skippedIndex) after \(failedIndex)" }
        )
        #expect(ranCallIndexes == [0, 1])
        #expect(outcomes == ["done 0", "Error: nothing matched field \"Message\"", "skipped 2 after 1", "skipped 3 after 1"])
        #expect(TrollToolChain.skippedResultText(failedToolName: "set_text_field").hasPrefix("Skipped: set_text_field"))
    }

    @Test func finishWaitsWhenTheSameTurnChangesTheScreen() {
        let changesTheScreen: (String) -> Bool = { screenChangingToolNames.contains($0) }
        #expect(TrollToolChain.mustWaitWithFinish(toolNames: ["press_keys", "finish"], changesTheScreen: changesTheScreen))
        #expect(TrollToolChain.mustWaitWithFinish(toolNames: ["set_text_field", "screenshot", "finish"], changesTheScreen: changesTheScreen))
        // Nothing on the screen changed: finishing right away is fine.
        #expect(!TrollToolChain.mustWaitWithFinish(toolNames: ["remember", "finish"], changesTheScreen: changesTheScreen))
        #expect(!TrollToolChain.mustWaitWithFinish(toolNames: ["finish"], changesTheScreen: changesTheScreen))
    }

    // MARK: - TrollBridgeKeyboardGuard (Hermes over MCP)

    @Test func hermesCannotTypeBlindAfterAFailedClick() {
        // The real 2026-11-19 16:21 sequence: click failed, then type + Return.
        var keyboardGuard = TrollBridgeKeyboardGuard()
        let clickDate = Date(timeIntervalSince1970: 1_000)
        keyboardGuard.record(toolName: "click", resultText: "Error: Take a screenshot first so coordinates are known.", at: clickDate)
        let typeRefusal = keyboardGuard.refusalText(forToolNamed: "type_text", at: clickDate.addingTimeInterval(2))
        #expect(typeRefusal?.hasPrefix("Error:") == true)
        #expect(keyboardGuard.refusalText(forToolNamed: "press_keys", at: clickDate.addingTimeInterval(5)) != nil)
        #expect(keyboardGuard.refusalText(forToolNamed: "paste_text", at: clickDate.addingTimeInterval(5)) != nil)
        // Looking is still allowed — that is how to aim again.
        #expect(keyboardGuard.refusalText(forToolNamed: "screenshot", at: clickDate.addingTimeInterval(5)) == nil)
    }

    @Test func aSuccessfulAimAllowsTypingAgain() {
        var keyboardGuard = TrollBridgeKeyboardGuard()
        let startDate = Date(timeIntervalSince1970: 1_000)
        keyboardGuard.record(toolName: "click_ui_element", resultText: "Error: nothing matched \"Message\"", at: startDate)
        #expect(keyboardGuard.refusalText(forToolNamed: "type_text", at: startDate.addingTimeInterval(1)) != nil)
        keyboardGuard.record(toolName: "click_ui_element", resultText: "Clicked \"Message\" in WhatsApp.", at: startDate.addingTimeInterval(3))
        #expect(keyboardGuard.refusalText(forToolNamed: "type_text", at: startDate.addingTimeInterval(4)) == nil)
    }

    @Test func typingWithoutAnyFailedAimIsAllowed() {
        var keyboardGuard = TrollBridgeKeyboardGuard()
        let startDate = Date(timeIntervalSince1970: 1_000)
        #expect(keyboardGuard.refusalText(forToolNamed: "type_text", at: startDate) == nil)
        // A failing tool that does not aim (reading the calendar) does not block typing.
        keyboardGuard.record(toolName: "list_events", resultText: "Error: No calendar access", at: startDate)
        #expect(keyboardGuard.refusalText(forToolNamed: "type_text", at: startDate.addingTimeInterval(1)) == nil)
    }

    @Test func anOldFailedAimNoLongerBlocks() {
        var keyboardGuard = TrollBridgeKeyboardGuard()
        let clickDate = Date(timeIntervalSince1970: 1_000)
        keyboardGuard.record(toolName: "click", resultText: "Error: Take a screenshot first so coordinates are known.", at: clickDate)
        #expect(keyboardGuard.refusalText(forToolNamed: "type_text", at: clickDate.addingTimeInterval(119)) != nil)
        // A new request minutes later starts clean.
        #expect(keyboardGuard.refusalText(forToolNamed: "type_text", at: clickDate.addingTimeInterval(121)) == nil)
    }

    @Test func theLocalBrainUsesTheConfiguredModelWhenItIsInstalled() {
        #expect(TrollLocalModelChoice.modelToUse(configuredModelName: "qwen3.5:4b-q4_K_M", installedModelNames: ["llama3.2:3b", "qwen3.5:4b-q4_K_M"]) == "qwen3.5:4b-q4_K_M")
        #expect(TrollLocalModelChoice.modelToUse(configuredModelName: "qwen3.5", installedModelNames: ["qwen3.5:latest", "qwen3.5:4b-q4_K_M"]) == "qwen3.5:latest")
        // The configured one wins even when another tag of the family sorts first.
        #expect(TrollLocalModelChoice.modelToUse(configuredModelName: "qwen3.5:9b", installedModelNames: ["qwen3.5:4b-q4_K_M", "qwen3.5:9b"]) == "qwen3.5:9b")
    }

    @Test func aMissingTagFallsBackToTheSameFamilyOnly() {
        // 2026-12-22: the .env asked for 4b-mlx, only 4b-q4_K_M was installed.
        #expect(TrollLocalModelChoice.modelToUse(configuredModelName: "qwen3.5:4b-mlx", installedModelNames: ["qwen3.5:4b-q4_K_M"]) == "qwen3.5:4b-q4_K_M")
        #expect(TrollLocalModelChoice.modelToUse(configuredModelName: "Qwen3.5:4b-mlx", installedModelNames: ["qwen3.5:4b-q4_K_M", "llama3.2:3b", "qwen3.5:9b"]) == "qwen3.5:4b-q4_K_M")
        // Another family may lack tools or vision: never picked silently.
        #expect(TrollLocalModelChoice.modelToUse(configuredModelName: "qwen3.5:4b-mlx", installedModelNames: ["llama3.2:3b"]) == nil)
        #expect(TrollLocalModelChoice.modelToUse(configuredModelName: "qwen3.5:4b-mlx", installedModelNames: []) == nil)
    }

    // MARK: Troll's cursor while it reads and thinks (TrollPointerMotion)

    @Test func theReadingPathCrossesTheWindowLineByLineInsideIt() {
        let window = CGRect(x: 100, y: 200, width: 1000, height: 600)
        let path = TrollPointerMotion.readingPath(over: window)
        #expect(path.count == 7) // three lines (start, end) and the resting point
        #expect(path.allSatisfy { window.insetBy(dx: 100, dy: 60).contains($0) })
        // Each line is read left to right, lines go down.
        for lineIndex in 0..<3 {
            #expect(path[lineIndex * 2].x < path[lineIndex * 2 + 1].x)
            #expect(path[lineIndex * 2].y == path[lineIndex * 2 + 1].y)
        }
        #expect(path[0].y < path[2].y && path[2].y < path[4].y)
        // It ends where the cursor rests on a window.
        #expect(path.last == CGPoint(x: 600, y: 290))
    }

    @Test func aTinyWindowIsNotSweptButPointedAt() {
        #expect(TrollPointerMotion.readingPath(over: CGRect(x: 10, y: 10, width: 30, height: 300)) == [CGPoint(x: 25, y: 160)])
        #expect(TrollPointerMotion.readingPath(over: .zero) == [.zero])
    }

    @Test func hoveringStaysCloseAndComesBack() {
        let center = CGPoint(x: 500, y: 400)
        for tenthOfASecond in 0...48 {
            let location = TrollPointerMotion.hoverLocation(around: center, elapsedSeconds: Double(tenthOfASecond) / 10)
            #expect(hypot(location.x - center.x, location.y - center.y) <= 12.01)
        }
        let afterOneLoop = TrollPointerMotion.hoverLocation(around: center, elapsedSeconds: TrollPointerMotion.secondsPerHoverLoop)
        #expect(abs(afterOneLoop.x - center.x) < 0.01 && abs(afterOneLoop.y - center.y) < 0.01)
        // It really moves in between.
        #expect(TrollPointerMotion.hoverLocation(around: center, elapsedSeconds: 0.6) != center)
    }

    @Test func longerTravelsTakeMoreFramesWithinLimits() {
        let start = CGPoint(x: 0, y: 0)
        #expect(TrollPointerMotion.frameCount(from: start, to: start) == 1)
        #expect(TrollPointerMotion.frameCount(from: start, to: CGPoint(x: 20, y: 0)) == 6)
        let shortTravel = TrollPointerMotion.frameCount(from: start, to: CGPoint(x: 400, y: 0))
        let longTravel = TrollPointerMotion.frameCount(from: start, to: CGPoint(x: 1600, y: 0))
        #expect(shortTravel < longTravel)
        #expect(TrollPointerMotion.frameCount(from: start, to: CGPoint(x: 90_000, y: 0)) == 60)
    }
}
