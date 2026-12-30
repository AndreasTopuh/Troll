//
//  TrollAgent.swift
//  leanring-buddy
//
//  Multi-step computer agent ("open VS Code, open my Demo project, change the
//  .env", "prompt Antigravity and tell me what it said"). The model works in a
//  loop: it calls tools (screenshot, click, type, keys, open app, shell, read /
//  edit files), sees the results, and finally calls `finish` with a short
//  report that Troll speaks.
//
//  The model is whatever TrollConfiguration says (OpenRouter Sonnet or local
//  Ollama) — this file only speaks the OpenAI-compatible tool-calling format.
//
//  Safety: risky shell commands (see ShellCommandSafety) and anything the model
//  flags with `ask_permission` (sending messages, deleting, pushing, paying)
//  wait for the user's ✓ / ✕ on the pill. Files are backed up before edits.
//

import AppKit
import Foundation

@MainActor
final class TrollAgent {
    struct Callbacks {
        /// Short text for the pill bubble ("Opening VS Code…").
        let reportStatus: (String) -> Void
        /// Speaks the question and waits for ✓ (true) or ✕ / timeout (false).
        let askPermission: (String) async -> Bool
        /// Short spoken progress line ("Opening Antigravity now, sir.").
        let narrate: (String) -> Void
        /// Troll's independent virtual cursor moved here (CoreGraphics global coordinates).
        let pointerMoved: (CGPoint) -> Void
        /// Troll clicked here (CoreGraphics global coordinates) — for the ripple.
        let pointerClicked: (CGPoint) -> Void
    }

    struct ToolOutcome {
        let resultText: String
        var screenshotJPEGData: Data?
        var screenshotPixelSize: CGSize?
        var screenshotScreenNumber: Int?
        var finalReport: String?
    }

    /// Serializes GUI-mutating operations (mouse clicks, typing, focus/window moves, permission prompts)
    /// across both parallel tool batches and concurrent background `do_task` workers.
    @MainActor
    final class AsyncSerialGate {
        private var isLocked = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func withLock<T>(_ operation: () async throws -> T) async rethrows -> T {
            if isLocked {
                await withCheckedContinuation { continuation in
                    waiters.append(continuation)
                }
            }
            isLocked = true
            defer {
                if !waiters.isEmpty {
                    let nextWaiter = waiters.removeFirst()
                    nextWaiter.resume()
                } else {
                    isLocked = false
                }
            }
            return try await operation()
        }
    }

    private static let sharedGUIGate = AsyncSerialGate()

    nonisolated private static let parallelReadOnlyToolNames: Set<String> = [
        "screenshot", "list_windows", "list_running", "list_browser_tabs",
        "system_status", "care_status", "read_file", "find_files", "read_webpage", "read_browser_tab",
        "list_events", "list_timers", "list_shortcuts", "list_backups",
        "read_memory", "get_clipboard", "remember", "forget",
        "search_memory", "find_skill", "use_skill"
    ]

    nonisolated private static let exclusiveGUIToolNames: Set<String> = [
        "click", "scroll", "drag", "type_text", "paste_text", "press_keys",
        "open_app", "open_path", "open_url", "move_window", "set_window_state",
        "open_browser_window", "switch_browser_tab", "list_ui_elements",
        "click_ui_element", "set_text_field", "click_menu_item",
        "get_selected_text", "ask_permission", "quit_app"
    ]

    nonisolated static func isParallelSafeTool(_ functionName: String) -> Bool {
        parallelReadOnlyToolNames.contains(functionName)
    }

    nonisolated static func requiresExclusiveGUILock(toolName: String) -> Bool {
        exclusiveGUIToolNames.contains(toolName)
    }

    /// Tools that change what is on the screen: their result must be SEEN
    /// before `finish` reports it (reading the UI or asking does not count).
    nonisolated static func changesTheScreen(_ toolName: String) -> Bool {
        requiresExclusiveGUILock(toolName: toolName) && !["list_ui_elements", "get_selected_text", "ask_permission"].contains(toolName)
    }

    private let agentEndpoint: AgentEndpoint
    private let chatClient: ChatCompletionsClient
    private let computerActionExecutor = ComputerActionExecutor()
    /// The latest screenshot; click coordinates are in its pixel space.
    private var latestScreenshotCapture: CompanionScreenCapture?
    /// The latest list_ui_elements result, so click_ui_element / set_text_field can use its numbers
    /// (each number = the exact element that listing saw; see resolveUIElement).
    private var latestUIElementListing: TrollUIAutomation.UIElementListing?
    /// A click happened since that listing: a LABEL is then looked up in a fresh listing
    /// (a new dialog may have its own "OK"); numbers stay exact and are checked live.
    private var uiElementListingMayBeOutdated = false

    /// Set for the duration of `run` so click/move helpers drive Troll's virtual cursor.
    private var reportPointerMove: ((CGPoint) -> Void)?
    private var reportPointerClick: ((CGPoint) -> Void)?
    private var virtualPointerEventLocation: CGPoint?
    /// Increases with every glide; an older, unfinished glide stops when it
    /// sees a newer one started (otherwise two glides would fight over the cursor).
    private var pointerGlideGeneration = 0
    /// A glide, reading sweep or hover of the current generation is playing.
    private var pointerAnimationIsRunning = false
    /// A cursor stops hovering after this long without news (a stuck model step).
    nonisolated static let longestPointerHoverSeconds = 45.0
    /// The cursor sweeps over what these read while they read (see TrollPointerMotion).
    nonisolated static let pointerSweepsWhileReadingToolNames: Set<String> = [
        "screenshot", "list_ui_elements", "read_browser_tab"
    ]

    /// Only the newest screenshots stay as images in the history; older ones
    /// become text. Keeps each step fast and cheap.
    nonisolated private static let maximumScreenshotsKeptInHistory = 2
    nonisolated private static let backupDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Troll/backups")

    init(agentEndpoint: AgentEndpoint) {
        self.agentEndpoint = agentEndpoint
        self.chatClient = ChatCompletionsClient(endpoint: agentEndpoint)
    }

    // MARK: - Loop

    /// Steps taken during the current run ("open_app Antigravity", …), saved to memory.
    private var stepSummariesForMemory: [String] = []
    /// "tool args → result" lines of the current run, for the self-review.
    private var stepLinesForSelfReview: [String] = []
    private var skillNamesUsedInCurrentRun: [String] = []
    private var totalReportedCostInDollarsForMemory = 0.0

    /// Runs the task, saves it to today's memory journal, and returns the spoken report.
    func run(
        task userTask: String,
        userSpokeIndonesian: Bool,
        previousExchanges: [(userTranscript: String, assistantResponse: String)] = [],
        callbacks: Callbacks
    ) async throws -> String {
        let taskStartDate = Date()
        stepSummariesForMemory = []
        stepLinesForSelfReview = []
        skillNamesUsedInCurrentRun = []
        totalReportedCostInDollarsForMemory = 0
        func saveToMemory(resultReport: String, didSucceed: Bool) {
            TrollDailyMemory.append(TrollDailyMemory.TaskRecord(
                startDate: taskStartDate,
                userRequest: userTask,
                stepSummaries: stepSummariesForMemory,
                resultReport: resultReport,
                didSucceed: didSucceed,
                durationInSeconds: Date().timeIntervalSince(taskStartDate),
                modelName: chatClient.modelName,
                costInDollars: totalReportedCostInDollarsForMemory > 0 ? totalReportedCostInDollarsForMemory : nil
            ))
        }
        // One clear everyday action ("open WhatsApp", "volume 30"): done at once,
        // no model step. Nil (not recognized, app not found / not running) =
        // the normal agent below takes it.
        if let fastCommand = TrollFastCommand.parse(userTask),
           let fastReport = await runFastCommand(fastCommand, userSpokeIndonesian: userSpokeIndonesian, callbacks: callbacks) {
            saveToMemory(resultReport: TrollSpeechBeats.stripVoiceTags(fastReport), didSucceed: true)
            return fastReport
        }
        do {
            let spokenReport = try await runTaskLoop(
                task: userTask,
                userSpokeIndonesian: userSpokeIndonesian,
                previousExchanges: previousExchanges,
                callbacks: callbacks
            )
            saveToMemory(resultReport: TrollSpeechBeats.stripVoiceTags(spokenReport), didSucceed: true)
            // Hermes-style learning: look back at real multi-step tasks in the
            // background and save a skill / memory so the next one is faster.
            TrollSelfReviewRunner.reviewInBackground(
                transcript: TrollSelfReview.TaskTranscript(
                    userRequest: userTask,
                    stepLines: stepLinesForSelfReview,
                    finalReport: TrollSpeechBeats.stripVoiceTags(spokenReport),
                    didSucceed: true,
                    toolCallCount: stepLinesForSelfReview.count,
                    usedSkillNames: skillNamesUsedInCurrentRun
                ),
                agentEndpoint: agentEndpoint
            )
            return spokenReport
        } catch is CancellationError {
            saveToMemory(resultReport: "Stopped by the user.", didSucceed: false)
            throw CancellationError()
        } catch {
            saveToMemory(resultReport: "Failed: \(error.localizedDescription)", didSucceed: false)
            throw error
        }
    }

    /// Runs a TrollFastCommand with the same tools the model would call, and
    /// returns the spoken report — or nil so the normal agent takes over (the
    /// app is not installed / not running under exactly that name, or a tool
    /// failed). Quitting still asks first, like the quit_app tool.
    private func runFastCommand(_ fastCommand: TrollFastCommand, userSpokeIndonesian: Bool, callbacks: Callbacks) async -> String? {
        let fastCommandStartDate = Date()
        let spokenReport: String
        let stepSummary: String
        switch fastCommand {
        case .openApp(let applicationName):
            guard let applicationURL = ComputerActionExecutor.findApplicationURL(named: applicationName) else { return nil }
            let installedName = applicationURL.deletingPathExtension().lastPathComponent
            callbacks.reportStatus("Opening \(installedName)…")
            do {
                try await Self.sharedGUIGate.withLock {
                    try await computerActionExecutor.openApplication(named: installedName, waitsUntilReadyForTyping: false)
                }
            } catch {
                return nil
            }
            spokenReport = userSpokeIndonesian ? "[happy] \(installedName) sudah terbuka, Pak." : "[happy] \(installedName) is open, sir."
            stepSummary = "open_app \(installedName)"

        case .quitApp(let applicationName):
            // Exact name only (the general lookup also matches parts of names).
            let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier
            guard let runningApplication = NSWorkspace.shared.runningApplications.first(where: { candidate in
                candidate.activationPolicy == .regular
                    && candidate.processIdentifier != ownProcessIdentifier
                    && ComputerActionExecutor.normalizeApplicationName(candidate.localizedName ?? "") == ComputerActionExecutor.normalizeApplicationName(applicationName)
            }) else { return nil }
            let runningName = runningApplication.localizedName ?? applicationName
            let approved = await Self.sharedGUIGate.withLock {
                await callbacks.askPermission("quit \(runningName)? Unsaved work there could be lost.")
            }
            if !approved {
                spokenReport = userSpokeIndonesian ? "Oke, \(runningName) tetap terbuka." : "Okay, \(runningName) stays open."
                stepSummary = "quit_app \(runningName) → the user said no"
                break
            }
            guard runningApplication.terminate() else { return nil }
            spokenReport = userSpokeIndonesian ? "[happy] \(runningName) sudah ditutup, Pak." : "[happy] \(runningName) is closed, sir."
            stepSummary = "quit_app \(runningName)"

        case .setVolume(let percent):
            let resultText = TrollUIAutomation.setOutputVolume(percent: percent)
            guard !TrollToolChain.isFailure(resultText: resultText) else { return nil }
            spokenReport = userSpokeIndonesian ? "Volume \(percent) persen." : "Volume at \(percent) percent."
            stepSummary = "set_volume \(percent)"

        case .mediaKey(let action, let times):
            let resultText = TrollSystemTools.pressMediaKey(action: action, times: times)
            guard !TrollToolChain.isFailure(resultText: resultText) else { return nil }
            spokenReport = userSpokeIndonesian ? "Sudah, Pak." : "Done, sir."
            stepSummary = "media_control \(action)"
        }
        stepSummariesForMemory.append(stepSummary)
        print("⚡ Fast command (no model step): \(stepSummary) in \(String(format: "%.2f", Date().timeIntervalSince(fastCommandStartDate)))s")
        return spokenReport
    }

    private func runTaskLoop(
        task userTask: String,
        userSpokeIndonesian: Bool,
        previousExchanges: [(userTranscript: String, assistantResponse: String)] = [],
        callbacks: Callbacks
    ) async throws -> String {
        if !agentEndpoint.isLocal && !agentEndpoint.hasCloudCredentials {
            let message = agentEndpoint.isBedrock
                ? AmazonBedrockError.missingCredentials.localizedDescription
                : "No API key for the cloud model. Add OPENROUTER_API_KEY to the .env file."
            throw NSError(domain: "TrollAgent", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }

        let frontmostApplicationName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown"
        var conversationMessages: [[String: Any]] = [
            ["role": "system", "content": Self.agentSystemPrompt(replyInIndonesian: userSpokeIndonesian)]
        ]
        // Earlier turns of this conversation, so "and now open the other one"
        // makes sense. Only the spoken text and key path hints are kept, never old screenshots.
        for previousExchange in previousExchanges.suffix(6) {
            conversationMessages.append(["role": "user", "content": previousExchange.userTranscript])
            conversationMessages.append(["role": "assistant", "content": TrollSpeechBeats.stripVoiceTags(previousExchange.assistantResponse)])
        }
        conversationMessages.append(
            ["role": "user", "content": """
            Task from the user (spoken, may contain speech-recognition mistakes): \(userTask)

            Do exactly this task and nothing else. Earlier turns are context only (what "it" or "that" refers to): never carry out a request from an earlier turn again, and if the user's sentence had other parts, another agent is already doing them at the same time.

            Context: home folder is \(NSHomeDirectory()). Frontmost app right now: \(frontmostApplicationName). Today is \(Date().formatted(date: .complete, time: .shortened)).
            Important: when continuing a recent task or opening a file mentioned in earlier turns or today's memory below, reuse the exact path or name directly instead of guessing or searching from scratch.
            \(Self.displayLayoutDescription(frontmostApplication: NSWorkspace.shared.frontmostApplication))

            \(Self.situationSnapshot())

            \(TrollLongTermFacts.factsForContext().map { "Things you remember about the user (long-term facts; use them instead of searching again):\n\($0)" } ?? "")

            \(TrollBoundedMemory.mac.contextBlock().map { "Things you learned about this Mac (your own notes; trust them over guessing):\n\($0)" } ?? "")

            \(Self.preloadedSkillBlock(forTask: userTask, noteUse: { [weak self] skillName in self?.skillNamesUsedInCurrentRun.append(skillName) }))

            \(TrollDailyMemory.todaysJournalForContext().map { "What you already did earlier today (from your memory journal). Do NOT redo finished steps; continue from where things are unless the user asks to redo:\n\($0)" } ?? "Memory: nothing recorded yet today.")
            """]
        )

        // Eyes open from the first step: cloud models get a picture of the
        // screen the user is working on, so they don't spend a whole model
        // round-trip (2-4 s) just asking to look. Local models stay text-only
        // (an image costs them ~9 s).
        let openingLookStartDate = Date()
        if !agentEndpoint.isLocal,
           let openingScreenshot = try? await takeScreenshot(
               screenNumber: Self.screenNumberOfFrontmostWindow(frontmostApplication: NSWorkspace.shared.frontmostApplication)
           ),
           let openingScreenshotData = openingScreenshot.screenshotJPEGData,
           let openingScreenshotPixelSize = openingScreenshot.screenshotPixelSize {
            conversationMessages.append(Self.screenshotUserMessage(
                jpegData: openingScreenshotData,
                pixelSize: openingScreenshotPixelSize,
                screenNumber: openingScreenshot.screenshotScreenNumber
            ))
            print("👁️ Opening screenshot of screen \(openingScreenshot.screenshotScreenNumber.map(String.init) ?? "?") attached in \(String(format: "%.2f", Date().timeIntervalSince(openingLookStartDate)))s")
        }

        var totalPromptTokens = 0
        var totalCompletionTokens = 0
        var totalReportedCostInDollars = 0.0
        var costLimitApprovalsGiven = 0
        let agentStartTime = Date()
        defer {
            let costText = totalReportedCostInDollars > 0 ? String(format: " ≈ $%.4f", totalReportedCostInDollars) : ""
            print("💰 Agent (\(chatClient.modelName)) used \(totalPromptTokens) prompt + \(totalCompletionTokens) completion tokens\(costText) in \(String(format: "%.1f", Date().timeIntervalSince(agentStartTime)))s")
        }

        callbacks.reportStatus(userSpokeIndonesian ? "Mengerjakan…" : "On it…")
        reportPointerMove = callbacks.pointerMoved
        reportPointerClick = callbacks.pointerClicked
        defer {
            reportPointerMove = nil
            reportPointerClick = nil
            virtualPointerEventLocation = nil
            pointerAnimationIsRunning = false
        }
        // The cursor shows up on the window in front and hovers while the model thinks its first step.
        if let frontWindowBounds = Self.largestWindowBounds(ofApplication: NSWorkspace.shared.frontmostApplication) {
            startPointerHover(at: Self.pointerAnchorPoint(forWindowBounds: frontWindowBounds))
        }

        for stepNumber in 1...agentEndpoint.maximumSteps {
            try Task.checkCancellation()
            let modelRequestStartTime = Date()
            let modelReply = try await chatClient.complete(messages: conversationMessages, tools: Self.toolDefinitions)
            print("⏱️ Step \(stepNumber) model time: \(String(format: "%.1f", Date().timeIntervalSince(modelRequestStartTime)))s | prompt \(modelReply.promptTokens) tokens, \(modelReply.cachedPromptTokens) from cache")
            totalPromptTokens += modelReply.promptTokens
            totalCompletionTokens += modelReply.completionTokens
            // OpenRouter reported $0.000000 for Sonnet served by Amazon Bedrock
            // (measured 2026-11-12), so a zero cost for a real request is
            // treated as "unknown" and estimated from the price table instead.
            let reportedStepCost = modelReply.reportedCostInDollars.flatMap { $0 > 0 ? $0 : nil }
            let stepCostInDollars = reportedStepCost
                ?? TrollSpendTracker.estimatedCostInDollars(
                    modelName: chatClient.modelName,
                    promptTokens: modelReply.promptTokens,
                    cachedPromptTokens: modelReply.cachedPromptTokens,
                    completionTokens: modelReply.completionTokens
                ) ?? 0
            totalReportedCostInDollars += stepCostInDollars
            totalReportedCostInDollarsForMemory += stepCostInDollars
            TrollSpendTracker.addSpend(stepCostInDollars)

            // Cost guard: ask before this task spends more than the limit
            // (and again at each further multiple of it).
            if totalReportedCostInDollars > agentEndpoint.taskCostLimitInDollars * Double(costLimitApprovalsGiven + 1) {
                let costQuestion = String(format: "this task has cost about $%.2f so far. Keep going?", totalReportedCostInDollars)
                guard await callbacks.askPermission(costQuestion) else {
                    return userSpokeIndonesian
                        ? String(format: "Saya berhenti, Pak. Tugas ini sudah memakai sekitar $%.2f.", totalReportedCostInDollars)
                        : String(format: "I stopped, sir. This task had already cost about $%.2f.", totalReportedCostInDollars)
                }
                costLimitApprovalsGiven += 1
            }
            try Task.checkCancellation()

            conversationMessages.append(Self.historySafeAssistantMessage(from: modelReply.assistantMessage))

            // No tool call means the model is answering directly.
            guard !modelReply.toolCalls.isEmpty else {
                let directAnswer = modelReply.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
                print("🤖 Agent step \(stepNumber): answered without tools (\(directAnswer.count) chars)")
                // An empty reply means the model produced nothing usable (for
                // example it ran out of tokens while thinking). Never report
                // that as success.
                guard !directAnswer.isEmpty else {
                    throw NSError(domain: "TrollAgent", code: 3, userInfo: [NSLocalizedDescriptionKey:
                        "The model \(chatClient.modelName) returned an empty answer."])
                }
                return directAnswer
            }

            // The model writes one short sentence next to its tool calls
            // ("Opening Antigravity now, sir.") — speak it so the user hears
            // progress instead of silence while Troll works.
            let progressNarration = modelReply.textContent.trimmingCharacters(in: .whitespacesAndNewlines)
            if !progressNarration.isEmpty && progressNarration.count <= 200 {
                callbacks.narrate(progressNarration)
            }

            let outcomes = await executeToolBatch(modelReply.toolCalls, callbacks: callbacks, stepNumber: stepNumber)
            try Task.checkCancellation()

            var screenshotMessagesToAppend: [[String: Any]] = []
            var finalReport: String?
            for (toolCall, toolOutcome) in zip(modelReply.toolCalls, outcomes) {
                stepSummariesForMemory.append(Self.memoryStepSummary(
                    functionName: toolCall.functionName,
                    argumentsJSON: toolCall.argumentsJSON,
                    resultText: toolOutcome.resultText
                ))
                if toolCall.functionName != "finish" {
                    stepLinesForSelfReview.append(Self.selfReviewStepLine(
                        functionName: toolCall.functionName,
                        argumentsJSON: toolCall.argumentsJSON,
                        resultText: toolOutcome.resultText
                    ))
                }
                // Every tool call must get a tool result right after the
                // assistant message, before any other message.
                conversationMessages.append([
                    "role": "tool",
                    "tool_call_id": toolCall.callID,
                    "content": toolOutcome.resultText
                ])
                if let screenshotJPEGData = toolOutcome.screenshotJPEGData, let screenshotPixelSize = toolOutcome.screenshotPixelSize {
                    screenshotMessagesToAppend.append(Self.screenshotUserMessage(
                        jpegData: screenshotJPEGData,
                        pixelSize: screenshotPixelSize,
                        screenNumber: toolOutcome.screenshotScreenNumber
                    ))
                }
                if let report = toolOutcome.finalReport {
                    finalReport = report
                }
            }
            conversationMessages.append(contentsOf: screenshotMessagesToAppend)
            Self.replaceOldScreenshotsWithText(in: &conversationMessages)

            if let finalReport {
                return finalReport
            }
        }

        return userSpokeIndonesian
            ? "Maaf Pak, langkahnya terlalu banyak, jadi saya berhenti. Coba perintah yang lebih spesifik."
            : "Sorry sir, that took too many steps so I stopped. Try a more specific request."
    }

    // MARK: - Concurrent Batch Execution

    /// Executes a batch of tool calls concurrently while preserving exact `toolCalls` ordering
    /// and serializing GUI/pointer/focus actions behind `sharedGUIGate`.
    func executeToolBatch(
        _ toolCalls: [ChatCompletionsClient.ToolCall],
        callbacks: Callbacks,
        stepNumber: Int,
        executor: (@MainActor @Sendable (ChatCompletionsClient.ToolCall, Callbacks) async -> ToolOutcome)? = nil
    ) async -> [ToolOutcome] {
        guard toolCalls.count > 1 else {
            guard let singleCall = toolCalls.first else { return [] }
            print("🤖 Agent step \(stepNumber): \(singleCall.functionName) \(singleCall.argumentsJSON.prefix(160))")
            return [await executeGuarded(toolCall: singleCall, callbacks: callbacks, executor: executor)]
        }

        let toolNames = toolCalls.map(\.functionName)
        if TrollToolChain.plan(toolNames: toolNames, isReadOnly: Self.isParallelSafeTool) == .inOrderStoppingAtFirstFailure {
            // A chain of actions (click a field, type, press Return, look):
            // one after another in the model's order; the first failure stops the rest.
            print("⛓️ Agent step \(stepNumber): running \(toolCalls.count) tools in order: \(toolNames.joined(separator: " → "))")
            let finishMustWait = TrollToolChain.mustWaitWithFinish(toolNames: toolNames, changesTheScreen: Self.changesTheScreen)
            return await TrollToolChain.runInOrderStoppingAtFirstFailure(
                count: toolCalls.count,
                run: { callIndex in
                    let toolCall = toolCalls[callIndex]
                    if finishMustWait && toolCall.functionName == "finish" {
                        print("🤖 Agent step \(stepNumber).\(callIndex + 1): finish held back — the result has not been seen yet")
                        return ToolOutcome(resultText: TrollToolChain.finishMustWaitResultText)
                    }
                    print("🤖 Agent step \(stepNumber).\(callIndex + 1): \(toolCall.functionName) \(toolCall.argumentsJSON.prefix(160))")
                    return await self.executeGuarded(toolCall: toolCall, callbacks: callbacks, executor: executor)
                },
                isFailure: { toolOutcome in TrollToolChain.isFailure(resultText: toolOutcome.resultText) },
                skippedAfterFailure: { skippedIndex, failedIndex in
                    print("🤖 Agent step \(stepNumber).\(skippedIndex + 1): \(toolCalls[skippedIndex].functionName) skipped — \(toolCalls[failedIndex].functionName) did not work")
                    return ToolOutcome(resultText: TrollToolChain.skippedResultText(failedToolName: toolCalls[failedIndex].functionName))
                }
            )
        }

        print("⚡ Agent step \(stepNumber): running \(toolCalls.count) tools concurrently: \(toolNames.joined(separator: ", "))")
        return await withTaskGroup(of: (Int, ToolOutcome).self) { group in
            for (index, toolCall) in toolCalls.enumerated() {
                group.addTask { @MainActor in
                    print("🤖 Agent step \(stepNumber).\(index + 1): \(toolCall.functionName) \(toolCall.argumentsJSON.prefix(160))")
                    let outcome = await self.executeGuarded(toolCall: toolCall, callbacks: callbacks, executor: executor)
                    return (index, outcome)
                }
            }
            var orderedOutcomes = Array<ToolOutcome?>(repeating: nil, count: toolCalls.count)
            for await (index, outcome) in group {
                orderedOutcomes[index] = outcome
            }
            return orderedOutcomes.map { $0 ?? ToolOutcome(resultText: "Error: tool execution missing outcome.") }
        }
    }

    private func executeGuarded(
        toolCall: ChatCompletionsClient.ToolCall,
        callbacks: Callbacks,
        executor: (@MainActor @Sendable (ChatCompletionsClient.ToolCall, Callbacks) async -> ToolOutcome)? = nil
    ) async -> ToolOutcome {
        let runTool: () async -> ToolOutcome = {
            if let executor {
                return await executor(toolCall, callbacks)
            }
            return await self.executeShowingPointer(toolCall: toolCall, callbacks: callbacks)
        }
        if Self.requiresExclusiveGUILock(toolName: toolCall.functionName) {
            return await Self.sharedGUIGate.withLock {
                await runTool()
            }
        }
        return await runTool()
    }

    // MARK: - Troll's cursor follows every action
    //
    // Clicks, scrolls and drags already move Troll's own cursor. Keyboard
    // shortcuts, typing and direct tools (open an app, move a window, switch
    // a tab) have a place on screen too but moved nothing, so the user could
    // not see where Troll was working. Now the cursor glides there as well.
    // It is only drawn in the overlay: the user's real mouse is not touched.

    /// The cursor goes to the focused control just BEFORE these act.
    nonisolated static let pointerGoesToFocusBeforeToolNames: Set<String> = [
        "type_text", "paste_text", "press_keys", "click_menu_item", "get_selected_text"
    ]
    /// The cursor goes to the affected app's window right AFTER these act
    /// (only then is the window where it will stay).
    nonisolated static let pointerGoesToWindowAfterToolNames: Set<String> = [
        "open_app", "open_path", "open_url", "move_window", "set_window_state",
        "open_browser_window", "switch_browser_tab"
    ]

    /// Where the cursor rests on a window: centered, a little below the title
    /// bar — visible without covering what the window shows.
    nonisolated static func pointerAnchorPoint(forWindowBounds windowBounds: CGRect) -> CGPoint {
        CGPoint(x: windowBounds.midX, y: windowBounds.minY + min(90, windowBounds.height / 3))
    }

    /// Bounds (CoreGraphics global coordinates, top-left origin) of an app's largest on-screen window.
    nonisolated static func largestWindowBounds(ofApplication application: NSRunningApplication?) -> CGRect? {
        guard let application,
              let windowInfoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return windowInfoList
            .filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == application.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }
            .compactMap { windowInfo -> CGRect? in
                guard let boundsDictionary = windowInfo[kCGWindowBounds as String] as? NSDictionary else { return nil }
                return CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary)
            }
            .max { $0.width * $0.height < $1.width * $1.height }
    }

    /// Center of the control that has keyboard focus (where typing lands), via Accessibility.
    static func focusedControlCenter() -> CGPoint? {
        var focusedElementReference: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focusedElementReference) == .success,
              let focusedElementReference, CFGetTypeID(focusedElementReference) == AXUIElementGetTypeID() else { return nil }
        let focusedElement = focusedElementReference as! AXUIElement
        var positionReference: CFTypeRef?
        var sizeReference: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focusedElement, kAXPositionAttribute as CFString, &positionReference) == .success,
              AXUIElementCopyAttributeValue(focusedElement, kAXSizeAttribute as CFString, &sizeReference) == .success,
              let positionReference, let sizeReference,
              CFGetTypeID(positionReference) == AXValueGetTypeID(), CFGetTypeID(sizeReference) == AXValueGetTypeID() else { return nil }
        var controlPosition = CGPoint.zero
        var controlSize = CGSize.zero
        guard AXValueGetValue(positionReference as! AXValue, .cgPoint, &controlPosition),
              AXValueGetValue(sizeReference as! AXValue, .cgSize, &controlSize),
              controlSize.width > 0, controlSize.height > 0 else { return nil }
        // A whole web page or document can be "the focused control"; its
        // center says little, so rest near its top-left where text starts.
        if controlSize.width > 700 || controlSize.height > 500 {
            return CGPoint(x: controlPosition.x + min(160, controlSize.width / 4), y: controlPosition.y + min(90, controlSize.height / 4))
        }
        return CGPoint(x: controlPosition.x + controlSize.width / 2, y: controlPosition.y + controlSize.height / 2)
    }

    private func pointerTargetLocation(forToolNamed functionName: String, argumentsJSON: String) -> CGPoint? {
        if Self.pointerGoesToFocusBeforeToolNames.contains(functionName) {
            return Self.focusedControlCenter()
                ?? Self.largestWindowBounds(ofApplication: NSWorkspace.shared.frontmostApplication).map(Self.pointerAnchorPoint(forWindowBounds:))
        }
        let toolArguments = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        let namedApplication = ["app", "name", "browser"]
            .compactMap { toolArguments[$0] as? String }
            .filter { !$0.isEmpty }
            .compactMap { TrollWindowManager.runningApplication(named: $0) }
            .first
        return Self.largestWindowBounds(ofApplication: namedApplication ?? NSWorkspace.shared.frontmostApplication)
            .map(Self.pointerAnchorPoint(forWindowBounds:))
    }

    /// Starts a glide without waiting for it, so showing the cursor never
    /// slows the action down. A newer glide replaces an unfinished one.
    /// The cursor then hovers where it landed until the next move.
    private func startPointerGlide(to targetLocation: CGPoint, showsTapRipple: Bool) {
        guard reportPointerMove != nil else { return }
        Task { @MainActor [weak self] in
            await self?.glideVirtualMousePointer(to: targetLocation)
            if showsTapRipple { self?.reportPointerClick?(targetLocation) }
            self?.startPointerHoverIfIdle()
        }
    }

    /// What a reading tool reads, for the cursor's sweep: the named screen for
    /// `screenshot`, else the named (or front) app's largest window, else the screen with the mouse.
    private func pointerReadingArea(forToolNamed functionName: String, argumentsJSON: String) -> CGRect? {
        guard Self.pointerSweepsWhileReadingToolNames.contains(functionName) else { return nil }
        let toolArguments = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8))) as? [String: Any] ?? [:]
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        func globalFrame(of screen: NSScreen) -> CGRect {
            CGRect(x: screen.frame.minX, y: primaryScreenHeight - screen.frame.maxY, width: screen.frame.width, height: screen.frame.height)
        }
        if functionName == "screenshot", let requestedScreenNumber = (toolArguments["screen"] as? Int) ?? (toolArguments["screen"] as? Double).map({ Int($0) }) {
            let screensLeftToRight = NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX }
            if screensLeftToRight.indices.contains(requestedScreenNumber - 1) {
                return globalFrame(of: screensLeftToRight[requestedScreenNumber - 1])
            }
        }
        let namedApplication = ["app", "browser"]
            .compactMap { toolArguments[$0] as? String }
            .filter { !$0.isEmpty }
            .compactMap { TrollWindowManager.runningApplication(named: $0) }
            .first
        if let windowBounds = Self.largestWindowBounds(ofApplication: namedApplication ?? NSWorkspace.shared.frontmostApplication) {
            return windowBounds
        }
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }.map(globalFrame(of:))
    }

    private func executeShowingPointer(toolCall: ChatCompletionsClient.ToolCall, callbacks: Callbacks) async -> ToolOutcome {
        if Self.pointerGoesToFocusBeforeToolNames.contains(toolCall.functionName),
           let focusLocation = pointerTargetLocation(forToolNamed: toolCall.functionName, argumentsJSON: toolCall.argumentsJSON) {
            startPointerGlide(to: focusLocation, showsTapRipple: true)
        }
        if let readingArea = pointerReadingArea(forToolNamed: toolCall.functionName, argumentsJSON: toolCall.argumentsJSON) {
            startPointerReadingSweep(along: TrollPointerMotion.readingPath(over: readingArea))
        }
        let toolOutcome = await execute(toolCall: toolCall, callbacks: callbacks)
        if Self.pointerGoesToWindowAfterToolNames.contains(toolCall.functionName),
           !toolOutcome.resultText.hasPrefix("Error"),
           let windowLocation = pointerTargetLocation(forToolNamed: toolCall.functionName, argumentsJSON: toolCall.argumentsJSON) {
            startPointerGlide(to: windowLocation, showsTapRipple: false)
        }
        // After a click or a fill the cursor rests where it acted; it keeps hovering while the model thinks.
        startPointerHoverIfIdle()
        return toolOutcome
    }

    // MARK: Cursor while reading and thinking

    /// Sweeps the cursor along `path` (a reading sweep), then hovers at its end. Not awaited.
    private func startPointerReadingSweep(along path: [CGPoint]) {
        guard reportPointerMove != nil, let restingLocation = path.last else { return }
        pointerGlideGeneration += 1
        let ownMotionGeneration = pointerGlideGeneration
        pointerAnimationIsRunning = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            for pathLocation in path {
                guard await self.travelVirtualPointer(to: pathLocation, motionGeneration: ownMotionGeneration) else { return }
            }
            await self.hoverVirtualPointer(around: restingLocation, motionGeneration: ownMotionGeneration)
        }
    }

    /// Hovers the cursor around `location` until the next move. Not awaited.
    private func startPointerHover(at location: CGPoint) {
        guard reportPointerMove != nil else { return }
        pointerGlideGeneration += 1
        let ownMotionGeneration = pointerGlideGeneration
        pointerAnimationIsRunning = true
        Task { @MainActor [weak self] in
            await self?.hoverVirtualPointer(around: location, motionGeneration: ownMotionGeneration)
        }
    }

    /// Hovers where the cursor is, unless something is already moving it.
    private func startPointerHoverIfIdle() {
        guard !pointerAnimationIsRunning, let currentLocation = virtualPointerEventLocation else { return }
        startPointerHover(at: currentLocation)
    }

    /// One eased travel in 16 ms frames. False when a newer motion took over or the task ended.
    private func travelVirtualPointer(to targetLocation: CGPoint, motionGeneration: Int) async -> Bool {
        let startLocation = virtualPointerEventLocation ?? targetLocation
        let travelFrameCount = TrollPointerMotion.frameCount(from: startLocation, to: targetLocation)
        for frameNumber in 1...travelFrameCount {
            guard motionGeneration == pointerGlideGeneration, reportPointerMove != nil else { return false }
            let linearProgress = Double(frameNumber) / Double(travelFrameCount)
            let easedProgress = linearProgress < 0.5
                ? 2 * linearProgress * linearProgress
                : 1 - pow(-2 * linearProgress + 2, 2) / 2
            let intermediateLocation = CGPoint(
                x: startLocation.x + (targetLocation.x - startLocation.x) * easedProgress,
                y: startLocation.y + (targetLocation.y - startLocation.y) * easedProgress
            )
            virtualPointerEventLocation = intermediateLocation
            reportPointerMove?(intermediateLocation)
            if travelFrameCount > 1 { try? await Task.sleep(nanoseconds: 16_000_000) }
        }
        return motionGeneration == pointerGlideGeneration
    }

    /// A small slow figure-eight around `center` (20 updates a second) until a newer
    /// motion, the end of the task, or `longestPointerHoverSeconds`.
    private func hoverVirtualPointer(around center: CGPoint, motionGeneration: Int) async {
        let hoverStartDate = Date()
        while motionGeneration == pointerGlideGeneration, reportPointerMove != nil,
              Date().timeIntervalSince(hoverStartDate) < Self.longestPointerHoverSeconds {
            let hoverLocation = TrollPointerMotion.hoverLocation(around: center, elapsedSeconds: Date().timeIntervalSince(hoverStartDate))
            virtualPointerEventLocation = hoverLocation
            reportPointerMove?(hoverLocation)
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if motionGeneration == pointerGlideGeneration {
            pointerAnimationIsRunning = false
            if reportPointerMove != nil { virtualPointerEventLocation = center }
        }
    }

    // MARK: - Tool Execution

    private func execute(toolCall: ChatCompletionsClient.ToolCall, callbacks: Callbacks) async -> ToolOutcome {
        let argumentsData = toolCall.argumentsJSON.data(using: .utf8) ?? Data()
        let toolArguments = (try? JSONSerialization.jsonObject(with: argumentsData)) as? [String: Any] ?? [:]
        func stringArgument(_ name: String) -> String { (toolArguments[name] as? String) ?? "" }
        func numberArgument(_ name: String) -> Double? {
            if let number = toolArguments[name] as? Double { return number }
            if let number = toolArguments[name] as? Int { return Double(number) }
            if let text = toolArguments[name] as? String { return Double(text) }
            return nil
        }

        do {
            switch toolCall.functionName {
            case "screenshot":
                let requestedScreenNumber = numberArgument("screen").map { Int($0) }
                callbacks.reportStatus(requestedScreenNumber.map { "Looking at screen \($0)…" } ?? "Looking at the screen…")
                return try await takeScreenshot(screenNumber: requestedScreenNumber)

            case "click":
                guard let pixelX = numberArgument("x"), let pixelY = numberArgument("y") else {
                    return ToolOutcome(resultText: "Error: click needs numeric x and y.")
                }
                callbacks.reportStatus("Clicking…")
                let clickCount = (toolArguments["double"] as? Bool == true) ? 2 : 1
                let isRightClick = stringArgument("button") == "right"
                try await clickAtScreenshotPixel(x: pixelX, y: pixelY, clickCount: clickCount, isRightClick: isRightClick)
                try await Task.sleep(nanoseconds: 400_000_000)
                return ToolOutcome(resultText: "Clicked at (\(Int(pixelX)), \(Int(pixelY))). Take a screenshot to see the result if needed.")

            case "scroll":
                guard let pixelX = numberArgument("x"), let pixelY = numberArgument("y") else {
                    return ToolOutcome(resultText: "Error: scroll needs numeric x and y.")
                }
                let scrollAmount = Int(numberArgument("amount") ?? 5)
                try await scrollAtScreenshotPixel(x: pixelX, y: pixelY, lines: stringArgument("direction") == "up" ? scrollAmount : -scrollAmount)
                return ToolOutcome(resultText: "Scrolled \(stringArgument("direction")).")

            case "type_text":
                let textToType = stringArgument("text")
                try await bringApplicationToFrontIfRequested(stringArgument("app"))
                callbacks.reportStatus("Typing…")
                computerActionExecutor.typeTextIntoFocusedApplication(textToType)
                if toolArguments["press_enter"] as? Bool == true {
                    try computerActionExecutor.pressKeyCombination("return")
                }
                return ToolOutcome(resultText: "Typed \(textToType.count) characters into \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "the focused app")\(toolArguments["press_enter"] as? Bool == true ? " and pressed Enter" : "").")

            case "paste_text":
                let textToPaste = stringArgument("text")
                try await bringApplicationToFrontIfRequested(stringArgument("app"))
                callbacks.reportStatus("Pasting text…")
                try await TrollUIAutomation.pasteText(textToPaste, using: computerActionExecutor)
                if toolArguments["press_enter"] as? Bool == true {
                    try computerActionExecutor.pressKeyCombination("return")
                }
                return ToolOutcome(resultText: "Pasted \(textToPaste.count) characters into \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "the focused app") (clipboard restored).")

            case "get_clipboard":
                let clipboardText = TrollUIAutomation.clipboardText()
                return ToolOutcome(resultText: clipboardText.isEmpty ? "The clipboard has no text." : "Clipboard text:\n\(clipboardText.prefix(6_000))")

            case "set_clipboard":
                TrollUIAutomation.setClipboardText(stringArgument("text"))
                return ToolOutcome(resultText: "Copied \(stringArgument("text").count) characters to the clipboard.")

            case "list_ui_elements":
                let applicationName = stringArgument("app")
                let searchQuery = stringArgument("query")
                callbacks.reportStatus(searchQuery.isEmpty
                    ? "Reading \(applicationName.isEmpty ? "the window" : applicationName)…"
                    : "Looking for \"\(searchQuery.prefix(30))\"…")
                let listing = try TrollUIAutomation.listUIElements(
                    applicationName: applicationName.isEmpty ? nil : applicationName,
                    query: searchQuery.isEmpty ? nil : searchQuery
                )
                latestUIElementListing = listing
                uiElementListingMayBeOutdated = false
                // Found what was searched for: the cursor goes there and hovers on it.
                if !searchQuery.isEmpty, let firstMatch = listing.entries.first, let matchFrame = TrollUIAutomation.liveFrame(of: firstMatch) {
                    startPointerGlide(to: CGPoint(x: matchFrame.midX, y: matchFrame.midY), showsTapRipple: false)
                }
                return ToolOutcome(resultText: listing.text)

            case "click_ui_element":
                let elementToClick = try resolveUIElement(
                    number: numberArgument("number").map { Int($0) },
                    label: stringArgument("label"),
                    applicationName: stringArgument("app"),
                    preferredRoles: ["Button", "Link", "MenuItem", "Tab", "Cell", "CheckBox", "RadioButton", "PopUpButton"]
                )
                callbacks.reportStatus("Clicking \"\(elementToClick.label.prefix(30))\"…")
                if let elementFrame = TrollUIAutomation.liveFrame(of: elementToClick) {
                    await glideVirtualMousePointer(to: CGPoint(x: elementFrame.midX, y: elementFrame.midY))
                }
                let pressOutcome = TrollUIAutomation.press(elementToClick)
                if !pressOutcome.didPress {
                    // Some apps ignore AXPress; use an atomic click at the element's center
                    // while restoring the user's physical mouse cursor immediately.
                    guard let elementCenter = pressOutcome.centerInTopLeftCoordinates else {
                        throw TrollUIAutomation.UIAutomationError.actionRefused("#\(elementToClick.elementNumber) \"\(elementToClick.label)\" cannot be pressed and has no place on screen to click")
                    }
                    try await clickAtEventLocation(elementCenter, clickCount: 1, isRightClick: false, skipVirtualGlide: true)
                } else if let elementCenter = pressOutcome.centerInTopLeftCoordinates {
                    reportPointerClick?(elementCenter)
                }
                uiElementListingMayBeOutdated = true // the window probably changed
                try await Task.sleep(nanoseconds: 400_000_000)
                return ToolOutcome(resultText: "Clicked #\(elementToClick.elementNumber) \(elementToClick.role) \"\(elementToClick.label)\"\(pressOutcome.didPress ? "" : " (with the mouse)"). List or screenshot again to see the result.")

            case "set_text_field":
                let fieldElement = try resolveUIElement(
                    number: numberArgument("number").map { Int($0) },
                    label: stringArgument("label"),
                    applicationName: stringArgument("app"),
                    preferredRoles: ["TextField", "TextArea", "SearchField", "ComboBox"]
                )
                callbacks.reportStatus("Filling \"\(fieldElement.label.prefix(30))\"…")
                if let fieldFrame = TrollUIAutomation.liveFrame(of: fieldElement) {
                    let fieldCenter = CGPoint(x: fieldFrame.midX, y: fieldFrame.midY)
                    await glideVirtualMousePointer(to: fieldCenter)
                    reportPointerClick?(fieldCenter)
                }
                try TrollUIAutomation.setText(stringArgument("text"), into: fieldElement)
                return ToolOutcome(resultText: "Filled #\(fieldElement.elementNumber) \"\(fieldElement.label)\" with \(stringArgument("text").count) characters.")

            case "click_menu_item":
                callbacks.reportStatus("Menu: \(stringArgument("path"))…")
                let menuResult = try TrollUIAutomation.clickMenuItem(
                    applicationName: stringArgument("app").isEmpty ? nil : stringArgument("app"),
                    menuPath: stringArgument("path")
                )
                return ToolOutcome(resultText: menuResult)

            case "drag":
                guard let startPixelX = numberArgument("from_x"), let startPixelY = numberArgument("from_y"),
                      let endPixelX = numberArgument("to_x"), let endPixelY = numberArgument("to_y") else {
                    return ToolOutcome(resultText: "Error: drag needs from_x, from_y, to_x, to_y (screenshot pixels).")
                }
                callbacks.reportStatus("Dragging…")
                let dragStartLocation = try globalEventLocation(forScreenshotPixelX: startPixelX, pixelY: startPixelY)
                let dragEndLocation = try globalEventLocation(forScreenshotPixelX: endPixelX, pixelY: endPixelY)
                await glideVirtualMousePointer(to: dragStartLocation)
                await TrollUIAutomation.drag(from: dragStartLocation, to: dragEndLocation) { [weak self] stepLocation in
                    self?.virtualPointerEventLocation = stepLocation
                    self?.reportPointerMove?(stepLocation)
                }
                return ToolOutcome(resultText: "Dragged from (\(Int(startPixelX)), \(Int(startPixelY))) to (\(Int(endPixelX)), \(Int(endPixelY))).")

            case "open_url":
                callbacks.reportStatus("Opening \(stringArgument("url").prefix(40))…")
                let openResult = await TrollUIAutomation.openURL(stringArgument("url"), browserName: stringArgument("browser"))
                try await Task.sleep(nanoseconds: 800_000_000)
                return ToolOutcome(resultText: openResult)

            case "find_files":
                callbacks.reportStatus("Searching files for \"\(stringArgument("query").prefix(30))\"…")
                return ToolOutcome(resultText: await TrollUIAutomation.findFiles(
                    query: stringArgument("query"),
                    searchInsideFiles: toolArguments["inside_files"] as? Bool == true,
                    folderPath: stringArgument("folder")
                ))

            case "set_volume":
                return ToolOutcome(resultText: TrollUIAutomation.setOutputVolume(percent: Int(numberArgument("percent") ?? 50)))

            case "quit_app":
                let applicationName = stringArgument("app")
                // Quitting can lose unsaved work, so always ask.
                guard await callbacks.askPermission("quit \(applicationName)? Unsaved work there could be lost.") else {
                    return ToolOutcome(resultText: "The user said NO. \(applicationName) stays open.")
                }
                return ToolOutcome(resultText: TrollUIAutomation.quitApplication(named: applicationName))

            case "press_keys":
                let keyCombination = stringArgument("keys").lowercased()
                callbacks.reportStatus("Pressing \(keyCombination)…")
                try computerActionExecutor.pressKeyCombination(keyCombination)
                return ToolOutcome(resultText: "Pressed \(keyCombination).")

            case "open_app":
                let applicationName = stringArgument("name")
                callbacks.reportStatus("Opening \(applicationName)…")
                try await computerActionExecutor.openApplication(named: applicationName)
                return ToolOutcome(resultText: "\(applicationName) is open and in front.")

            case "run_shell":
                let shellCommand = stringArgument("command")
                // Every shell command is asked first (the user: "scripts can be
                // dangerous"), with the reason when it looks risky.
                let riskReason = ShellCommandSafety.riskReason(forShellCommand: shellCommand)
                let permissionQuestion = riskReason.map { "May I \($0)? Command: \(shellCommand.prefix(120))" }
                    ?? "May I run this command? \(shellCommand.prefix(120))"
                let approved = await Self.sharedGUIGate.withLock {
                    await callbacks.askPermission(permissionQuestion)
                }
                guard approved else {
                    return ToolOutcome(resultText: "The user DENIED this command. Do not run it; find another way or stop and report.")
                }
                callbacks.reportStatus("Running: \(shellCommand.prefix(48))")
                let shellOutput = await Self.runShellCommand(shellCommand, timeoutInSeconds: 60)
                return ToolOutcome(resultText: shellOutput)

            case "read_file":
                let fileURL = Self.fileURL(fromPath: stringArgument("path"))
                callbacks.reportStatus("Reading \(fileURL.lastPathComponent)…")
                let fileText = try String(contentsOf: fileURL, encoding: .utf8)
                let truncatedFileText = fileText.count > 20_000 ? String(fileText.prefix(20_000)) + "\n…(truncated)" : fileText
                return ToolOutcome(resultText: truncatedFileText)

            case "write_file":
                let fileURL = Self.fileURL(fromPath: stringArgument("path"))
                callbacks.reportStatus("Writing \(fileURL.lastPathComponent)…")
                try Self.backUpFileIfItExists(fileURL)
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try stringArgument("content").write(to: fileURL, atomically: true, encoding: .utf8)
                return ToolOutcome(resultText: "Wrote \(fileURL.path).")

            case "replace_in_file":
                let fileURL = Self.fileURL(fromPath: stringArgument("path"))
                callbacks.reportStatus("Editing \(fileURL.lastPathComponent)…")
                let originalText = try String(contentsOf: fileURL, encoding: .utf8)
                let textToFind = stringArgument("old_text")
                let occurrenceCount = textToFind.isEmpty ? 0 : originalText.components(separatedBy: textToFind).count - 1
                guard occurrenceCount == 1 else {
                    return ToolOutcome(resultText: "Error: old_text found \(occurrenceCount) times (must be exactly once). Read the file and copy the exact text.")
                }
                try Self.backUpFileIfItExists(fileURL)
                try originalText.replacingOccurrences(of: textToFind, with: stringArgument("new_text"))
                    .write(to: fileURL, atomically: true, encoding: .utf8)
                return ToolOutcome(resultText: "Edited \(fileURL.path) (backup saved).")

            case "wait":
                let secondsToWait = min(max(numberArgument("seconds") ?? 1, 0.2), 10)
                callbacks.reportStatus("Waiting…")
                try await Task.sleep(nanoseconds: UInt64(secondsToWait * 1_000_000_000))
                return ToolOutcome(resultText: "Waited \(secondsToWait) seconds.")

            case "ask_permission":
                let wasApproved = await callbacks.askPermission(stringArgument("question"))
                return ToolOutcome(resultText: wasApproved ? "The user said YES. Go ahead." : "The user said NO. Do not do it.")

            case "list_windows":
                callbacks.reportStatus("Checking open windows and running apps…")
                return ToolOutcome(resultText: TrollWindowManager.formattedWindowsAndAppsReport())

            case "list_running":
                let query = stringArgument("query")
                callbacks.reportStatus("Inspecting running apps, servers, and active tasks…")
                let report = await TrollSystemTools.listRunningActivity(filterQuery: query.isEmpty ? nil : query)
                return ToolOutcome(resultText: report)

            case "list_browser_tabs":
                let browserName = stringArgument("browser")
                let query = stringArgument("query")
                callbacks.reportStatus("Reading open browser tabs…")
                let report = TrollWindowManager.formattedBrowserTabsReport(
                    browserName: browserName.isEmpty ? nil : browserName,
                    filterQuery: query.isEmpty ? nil : query
                )
                return ToolOutcome(resultText: report)

            case "switch_browser_tab":
                let browserName = stringArgument("browser")
                let query = stringArgument("query")
                let targetScreenNumber = numberArgument("screen").map { Int($0) }
                let windowIndex = numberArgument("window_index").map { Int($0) }
                let tabIndex = numberArgument("tab_index").map { Int($0) }
                let placement = stringArgument("placement").isEmpty ? "fill" : stringArgument("placement")
                let openInNewWindow = (toolArguments["new_window"] as? Bool) ?? false
                callbacks.reportStatus("Switching browser tab…")
                let result = try await TrollWindowManager.switchBrowserTab(
                    browserName: browserName.isEmpty ? nil : browserName,
                    tabQuery: query.isEmpty ? nil : query,
                    windowIndex: windowIndex,
                    tabIndex: tabIndex,
                    moveToScreen: targetScreenNumber,
                    placement: placement,
                    openInNewWindow: openInNewWindow
                )
                return ToolOutcome(resultText: result)

            case "move_window":
                let applicationName = stringArgument("app")
                guard let targetScreenNumber = numberArgument("screen").map({ Int($0) }) else {
                    return ToolOutcome(resultText: "Error: move_window needs a screen number.")
                }
                callbacks.reportStatus("Moving \(applicationName) to screen \(targetScreenNumber)…")
                let moveResult = try await TrollWindowManager.moveWindow(
                    applicationName: applicationName,
                    titleFragment: stringArgument("window_title"),
                    toScreenNumber: targetScreenNumber,
                    placement: stringArgument("placement").isEmpty ? "fill" : stringArgument("placement")
                )
                return ToolOutcome(resultText: moveResult)

            case "set_window_state":
                let applicationName = stringArgument("app")
                callbacks.reportStatus("\(stringArgument("state").capitalized) \(applicationName)…")
                return ToolOutcome(resultText: try await TrollWindowManager.setWindowState(
                    applicationName: applicationName,
                    titleFragment: stringArgument("window_title"),
                    state: stringArgument("state")
                ))

            case "open_browser_window":
                let browserName = stringArgument("browser").isEmpty ? "Google Chrome" : stringArgument("browser")
                callbacks.reportStatus("Opening a new \(browserName) window…")
                return ToolOutcome(resultText: try await TrollWindowManager.openBrowserWindow(
                    browserName: browserName,
                    url: stringArgument("url"),
                    screenNumber: numberArgument("screen").map { Int($0) },
                    placement: stringArgument("placement").isEmpty ? "fill" : stringArgument("placement")
                ))

            case "list_events":
                callbacks.reportStatus("Checking your calendar…")
                return ToolOutcome(resultText: await TrollCalendarTools.listEvents(dayDescription: stringArgument("day").isEmpty ? "today" : stringArgument("day")))

            case "create_event":
                callbacks.reportStatus("Adding \"\(stringArgument("title").prefix(30))\" to your calendar…")
                return ToolOutcome(resultText: await TrollCalendarTools.createEvent(
                    title: stringArgument("title"),
                    startText: stringArgument("start"),
                    durationInMinutes: Int(numberArgument("duration_minutes") ?? 60),
                    location: stringArgument("location").isEmpty ? nil : stringArgument("location")
                ))

            case "create_reminder":
                callbacks.reportStatus("Adding a reminder…")
                return ToolOutcome(resultText: await TrollCalendarTools.createReminder(title: stringArgument("title"), dueText: stringArgument("due")))

            case "set_timer":
                return ToolOutcome(resultText: TrollTimerCenter.shared.schedule(afterMinutes: numberArgument("minutes") ?? 5, message: stringArgument("message")))

            case "list_timers":
                return ToolOutcome(resultText: TrollTimerCenter.shared.listTimers())

            case "cancel_timer":
                return ToolOutcome(resultText: TrollTimerCenter.shared.cancelTimer(timerID: Int(numberArgument("id") ?? -1)))

            case "media_control":
                return ToolOutcome(resultText: TrollSystemTools.pressMediaKey(action: stringArgument("action"), times: Int(numberArgument("times") ?? 1)))

            case "system_status":
                callbacks.reportStatus("Checking the Mac…")
                return ToolOutcome(resultText: await TrollSystemTools.systemStatus())

            case "care_status":
                callbacks.reportStatus("Reading Troll Care…")
                return ToolOutcome(resultText: TrollWellbeingMonitor.shared.careReport(detail: stringArgument("detail")))

            case "care_feedback":
                callbacks.reportStatus("Telling Troll Care…")
                let feedbackTiming = stringArgument("timing")
                return ToolOutcome(resultText: TrollWellbeingMonitor.shared.applyCareFeedback(
                    correction: stringArgument("correction").isEmpty ? "none" : stringArgument("correction"),
                    activity: stringArgument("activity").isEmpty ? "none" : stringArgument("activity"),
                    timing: feedbackTiming.isEmpty ? "doing_now" : feedbackTiming,
                    note: stringArgument("note")
                ))

            case "read_webpage":
                callbacks.reportStatus("Reading \(stringArgument("url").prefix(40))…")
                return ToolOutcome(resultText: await TrollSystemTools.readWebpage(urlText: stringArgument("url")))

            case "read_browser_tab":
                let browserName = stringArgument("browser")
                let tabQuery = stringArgument("query")
                callbacks.reportStatus("Reading the page in the browser…")
                let pageReport = await TrollBrowserPageReader.readBrowserTab(
                    browserName: browserName.isEmpty ? nil : browserName,
                    tabQuery: tabQuery.isEmpty ? nil : tabQuery
                )
                return ToolOutcome(resultText: pageReport)

            case "open_path":
                callbacks.reportStatus("Opening \(TrollAgent.fileURL(fromPath: stringArgument("path")).lastPathComponent)…")
                let openResult = await TrollSystemTools.openPath(stringArgument("path"), applicationName: stringArgument("app"))
                try await Task.sleep(nanoseconds: 1_000_000_000)
                return ToolOutcome(resultText: openResult)

            case "save_screenshot":
                callbacks.reportStatus("Saving a screenshot…")
                return ToolOutcome(resultText: await TrollSystemTools.saveScreenshotToDesktop())

            case "use_skill":
                guard let (requestedSkill, isFromLibrary) = TrollSkills.skillIncludingLibrary(named: stringArgument("name")) else {
                    return ToolOutcome(resultText: "No skill named \"\(stringArgument("name"))\". Known skills:\n\(TrollSkills.skillIndexForContext() ?? "(none)")\nSearch more with find_skill.")
                }
                callbacks.reportStatus("Using skill \(requestedSkill.name)…")
                if !isFromLibrary {
                    TrollSkills.recordUse(ofSkillNamed: requestedSkill.name)
                    skillNamesUsedInCurrentRun.append(requestedSkill.name)
                }
                return ToolOutcome(resultText: "Skill \(requestedSkill.name) — \(requestedSkill.description)\n\n\(isFromLibrary ? TrollSkills.librarySkillNotice + "\n\n" : "")\(String(requestedSkill.instructions.prefix(8_000)))")

            case "find_skill":
                callbacks.reportStatus("Looking for a skill…")
                return ToolOutcome(resultText: TrollSkills.formattedFindSkillsReport(query: stringArgument("query")))

            case "patch_skill":
                callbacks.reportStatus("Improving skill \(stringArgument("name").prefix(30))…")
                return ToolOutcome(resultText: TrollSkills.patch(
                    skillNamed: stringArgument("name"),
                    replacing: stringArgument("old_text"),
                    with: stringArgument("new_text")
                ))

            case "search_memory":
                callbacks.reportStatus("Searching my memory…")
                return ToolOutcome(resultText: TrollMemorySearch.searchRecordedJournals(query: stringArgument("query")))

            case "save_skill":
                return ToolOutcome(resultText: TrollSkills.save(TrollSkills.Skill(
                    name: stringArgument("name"),
                    description: stringArgument("description"),
                    instructions: stringArgument("instructions")
                )))

            case "schedule_task":
                callbacks.reportStatus("Scheduling \"\(stringArgument("title").prefix(30))\"…")
                return ToolOutcome(resultText: TrollScheduler.shared.schedule(
                    title: stringArgument("title"),
                    task: stringArgument("task"),
                    whenText: stringArgument("when")
                ))

            case "list_scheduled_tasks":
                return ToolOutcome(resultText: TrollScheduler.shared.listScheduledTasks())

            case "cancel_scheduled_task":
                return ToolOutcome(resultText: TrollScheduler.shared.cancel(taskID: Int(numberArgument("id") ?? -1)))

            case "remember":
                // "user" = who the user is; "mac" = what Troll learned about this Mac.
                let memoryStore = TrollBoundedMemory.store(for: stringArgument("about") == "mac" ? .mac : .user)
                let replacedFragment = stringArgument("replaces")
                return ToolOutcome(resultText: replacedFragment.isEmpty
                    ? memoryStore.add(stringArgument("fact"))
                    : memoryStore.replace(entryContaining: replacedFragment, with: stringArgument("fact")))

            case "forget":
                let userForgetResult = TrollBoundedMemory.user.remove(entriesContaining: stringArgument("fact"), requireSingleMatch: false)
                let macForgetResult = TrollBoundedMemory.mac.remove(entriesContaining: stringArgument("fact"), requireSingleMatch: false)
                let didForgetSomething = userForgetResult.hasPrefix("Forgot") || macForgetResult.hasPrefix("Forgot")
                return ToolOutcome(resultText: didForgetSomething
                    ? [userForgetResult, macForgetResult].filter { $0.hasPrefix("Forgot") }.joined(separator: " ")
                    : userForgetResult)

            case "get_selected_text":
                callbacks.reportStatus("Reading your selection…")
                let selectedText = await TrollSelectedText.selectedText(using: computerActionExecutor)
                return ToolOutcome(resultText: selectedText.isEmpty
                    ? "Nothing is selected in \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "the frontmost app")."
                    : "Selected text in \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "the app"):\n\(selectedText.prefix(12_000))")

            case "list_shortcuts":
                return ToolOutcome(resultText: await TrollShortcuts.listShortcuts())

            case "run_shortcut":
                callbacks.reportStatus("Running shortcut \"\(stringArgument("name"))\"…")
                return ToolOutcome(resultText: await TrollShortcuts.runShortcut(named: stringArgument("name"), inputText: stringArgument("input")))

            case "list_backups":
                let matchingBackups = TrollBackups.backups(matching: stringArgument("name"))
                return ToolOutcome(resultText: matchingBackups.isEmpty ? "No backups found." : "Backups (newest first):\n" + matchingBackups.prefix(30).joined(separator: "\n"))

            case "restore_backup":
                callbacks.reportStatus("Restoring a backup…")
                return ToolOutcome(resultText: TrollBackups.restore(backupFileName: stringArgument("backup"), toPath: stringArgument("path")))

            case "read_memory":
                let dayDescription = stringArgument("day")
                callbacks.reportStatus("Checking my memory…")
                guard let requestedDate = TrollDailyMemory.date(fromDayDescription: dayDescription) else {
                    return ToolOutcome(resultText: "Unknown day \"\(dayDescription)\". Use today, yesterday, or YYYY-MM-DD. Days with memory: \(TrollDailyMemory.recordedDays().prefix(14).joined(separator: ", "))")
                }
                let journalText = TrollDailyMemory.journalText(for: requestedDate)
                    ?? "Nothing recorded on \(TrollDailyMemory.dayFileName(for: requestedDate).dropLast(3)). Days with memory: \(TrollDailyMemory.recordedDays().prefix(14).joined(separator: ", "))"
                return ToolOutcome(resultText: String(journalText.suffix(8_000)))

            case "finish":
                return ToolOutcome(resultText: "Finished.", finalReport: stringArgument("report"))

            default:
                return ToolOutcome(resultText: "Error: unknown tool \(toolCall.functionName).")
            }
        } catch is CancellationError {
            return ToolOutcome(resultText: "Cancelled by the user.")
        } catch {
            return ToolOutcome(resultText: "Error: \(error.localizedDescription)")
        }
    }

    /// The element click_ui_element / set_text_field means, the NOCA way:
    /// - a NUMBER must come from the saved listing of that app (no app named = the app last listed)
    ///   and the element must still exist and show the same label — otherwise the call is refused
    ///   and nothing is clicked; a number is never looked up in a different, newer listing;
    /// - a LABEL alone is looked up in the saved listing while nothing was clicked since,
    ///   else in a fresh listing of the window.
    private func resolveUIElement(number requestedNumber: Int?, label requestedLabel: String, applicationName: String, preferredRoles: Set<String>) throws -> TrollUIAutomation.UIElementEntry {
        let requestedApplicationName = applicationName.isEmpty ? nil : applicationName
        let savedListing = latestUIElementListing.flatMap { listing -> TrollUIAutomation.UIElementListing? in
            guard let requestedApplicationName else { return listing }
            let requestedProcessIdentifier = TrollUIAutomation.runningApplication(named: requestedApplicationName)?.processIdentifier
            return requestedProcessIdentifier == listing.processIdentifier ? listing : nil
        }

        if let requestedNumber {
            let checkResult = TrollUIElementReference.checkNumber(
                requestedNumber,
                requestedLabel: requestedLabel,
                listing: savedListing?.descriptions,
                liveLabel: { listedNumber in savedListing?.entry(numbered: listedNumber).flatMap(TrollUIAutomation.liveLabel(of:)) }
            )
            switch checkResult {
            case .success(let checkedDescription):
                guard let checkedEntry = savedListing?.entry(numbered: checkedDescription.number) else {
                    throw TrollUIElementReferenceProblem.noListing(number: requestedNumber)
                }
                return checkedEntry
            case .failure(let referenceProblem):
                throw referenceProblem
            }
        }

        if !uiElementListingMayBeOutdated, let savedListing,
           let savedMatch = TrollUIElementReference.bestMatch(in: savedListing.descriptions, labelFragment: requestedLabel, preferredRoles: preferredRoles),
           let savedEntry = savedListing.entry(numbered: savedMatch.number),
           TrollUIAutomation.liveLabel(of: savedEntry) == savedMatch.label {
            return savedEntry
        }
        let freshListing = try TrollUIAutomation.listUIElements(applicationName: requestedApplicationName ?? savedListing?.applicationName)
        latestUIElementListing = freshListing
        uiElementListingMayBeOutdated = false
        guard let freshMatch = TrollUIElementReference.bestMatch(in: freshListing.descriptions, labelFragment: requestedLabel, preferredRoles: preferredRoles),
              let freshEntry = freshListing.entry(numbered: freshMatch.number) else {
            throw TrollUIAutomation.UIAutomationError.nothingMatched("\"\(requestedLabel)\"")
        }
        return freshEntry
    }

    /// Activates `applicationName` (when given) so typing lands in that app.
    private func bringApplicationToFrontIfRequested(_ applicationName: String) async throws {
        guard !applicationName.isEmpty else { return }
        guard let runningApplication = TrollUIAutomation.runningApplication(named: applicationName) else {
            try await computerActionExecutor.openApplication(named: applicationName)
            return
        }
        runningApplication.activate()
        try await Task.sleep(nanoseconds: 350_000_000)
    }

    // MARK: Screen

    /// Screenshot of one display: `screenNumber` (1-based, as listed in the
    /// result) or, by default, the screen the mouse is on. Clicks and scrolls
    /// afterwards use this screen's pixel coordinates.
    private func takeScreenshot(screenNumber requestedScreenNumber: Int?) async throws -> ToolOutcome {
        // The capture utility puts the mouse's screen first, so its numbering
        // changes whenever the mouse moves — which made the agent mix screens
        // up. Number displays left to right instead, the same every time.
        let allScreenCaptures = try await CompanionScreenCaptureUtility.captureAllScreensAsJPEG()
            .sorted { firstCapture, secondCapture in
                firstCapture.displayFrame.minX != secondCapture.displayFrame.minX
                    ? firstCapture.displayFrame.minX < secondCapture.displayFrame.minX
                    : firstCapture.displayFrame.minY < secondCapture.displayFrame.minY
            }
        guard !allScreenCaptures.isEmpty else {
            return ToolOutcome(resultText: "Error: no screen could be captured.")
        }
        let selectedScreenIndex: Int
        if let requestedScreenNumber, (1...allScreenCaptures.count).contains(requestedScreenNumber) {
            selectedScreenIndex = requestedScreenNumber - 1
        } else {
            selectedScreenIndex = allScreenCaptures.firstIndex(where: { $0.isCursorScreen }) ?? 0
        }
        let selectedScreenCapture = allScreenCaptures[selectedScreenIndex]
        latestScreenshotCapture = selectedScreenCapture

        let screenList = allScreenCaptures.enumerated().map { screenIndex, screenCapture in
            "screen \(screenIndex + 1) \"\(Self.displayName(forFrame: screenCapture.displayFrame))\": \(screenCapture.displayWidthInPoints)x\(screenCapture.displayHeightInPoints)\(screenCapture.isCursorScreen ? " (mouse is here)" : "")\(screenIndex == selectedScreenIndex ? " ← this screenshot" : "")"
        }.joined(separator: "; ")
        let pixelSize = CGSize(width: selectedScreenCapture.screenshotWidthInPixels, height: selectedScreenCapture.screenshotHeightInPixels)
        let selectedScreenNumber = selectedScreenIndex + 1
        return ToolOutcome(
            resultText: "Screenshot of screen \(selectedScreenNumber) of \(allScreenCaptures.count) (\(Int(pixelSize.width))x\(Int(pixelSize.height)) px), attached in the next message. Displays: \(screenList). You can take screenshots of multiple screens in one turn.",
            screenshotJPEGData: selectedScreenCapture.imageData,
            screenshotPixelSize: pixelSize,
            screenshotScreenNumber: selectedScreenNumber
        )
    }

    /// Converts screenshot pixels (top-left origin) to global screen points
    /// in the CoreGraphics space that mouse events use.
    private func globalEventLocation(forScreenshotPixelX pixelX: Double, pixelY: Double) throws -> CGPoint {
        guard let latestScreenshotCapture else {
            throw NSError(domain: "TrollAgent", code: 2, userInfo: [NSLocalizedDescriptionKey: "Take a screenshot first so coordinates are known."])
        }
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? latestScreenshotCapture.displayFrame.height
        let captureWidthInPixels = max(1.0, Double(latestScreenshotCapture.screenshotWidthInPixels))
        let captureHeightInPixels = max(1.0, Double(latestScreenshotCapture.screenshotHeightInPixels))
        let displayTopInCG = primaryScreenHeight - latestScreenshotCapture.displayFrame.maxY
        let pointX = latestScreenshotCapture.displayFrame.minX
            + (CGFloat(pixelX / captureWidthInPixels) * latestScreenshotCapture.displayFrame.width)
        let pointY = displayTopInCG
            + (CGFloat(pixelY / captureHeightInPixels) * latestScreenshotCapture.displayFrame.height)
        return CGPoint(x: pointX, y: pointY)
    }

    /// Moves Troll's independent visual virtual cursor to `targetLocation` in smooth
    /// ease-in-out steps without posting hardware `.mouseMoved` events (so the user's
    /// physical mouse is never hijacked or pulled away).
    private func glideVirtualMousePointer(to targetLocation: CGPoint) async {
        pointerGlideGeneration += 1
        let ownGlideGeneration = pointerGlideGeneration
        pointerAnimationIsRunning = true
        defer { if ownGlideGeneration == pointerGlideGeneration { pointerAnimationIsRunning = false } }
        let startLocation: CGPoint
        if let existingLocation = virtualPointerEventLocation {
            startLocation = existingLocation
        } else {
            let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? (latestScreenshotCapture?.displayFrame.height ?? targetLocation.y)
            let displayMinX = latestScreenshotCapture?.displayFrame.minX ?? (targetLocation.x - 110)
            let displayMinY = latestScreenshotCapture.map { primaryScreenHeight - $0.displayFrame.maxY } ?? (targetLocation.y - 70)
            startLocation = CGPoint(
                x: max(displayMinX + 12, targetLocation.x - 110),
                y: max(displayMinY + 12, targetLocation.y - 70)
            )
        }

        let travelDistance = hypot(targetLocation.x - startLocation.x, targetLocation.y - startLocation.y)
        let glideStepCount = travelDistance < 4 ? 1 : 22
        for glideStepNumber in 1...glideStepCount {
            if Task.isCancelled || ownGlideGeneration != pointerGlideGeneration { return }
            let linearProgress = Double(glideStepNumber) / Double(glideStepCount)
            // Ease-in-out: slow start, fast middle, gentle landing.
            let easedProgress = linearProgress < 0.5
                ? 2 * linearProgress * linearProgress
                : 1 - pow(-2 * linearProgress + 2, 2) / 2
            let intermediateLocation = CGPoint(
                x: startLocation.x + (targetLocation.x - startLocation.x) * easedProgress,
                y: startLocation.y + (targetLocation.y - startLocation.y) * easedProgress
            )
            virtualPointerEventLocation = intermediateLocation
            reportPointerMove?(intermediateLocation)
            if glideStepCount > 1 {
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
        }
        guard ownGlideGeneration == pointerGlideGeneration else { return }
        virtualPointerEventLocation = targetLocation
    }

    private func clickAtScreenshotPixel(x pixelX: Double, y pixelY: Double, clickCount: Int, isRightClick: Bool) async throws {
        let clickLocation = try globalEventLocation(forScreenshotPixelX: pixelX, pixelY: pixelY)
        try await clickAtEventLocation(clickLocation, clickCount: clickCount, isRightClick: isRightClick)
    }

    /// Glides Troll's virtual pointer to `clickLocation` and dispatches an atomic click
    /// while restoring the user's physical cursor immediately afterwards.
    private func clickAtEventLocation(
        _ clickLocation: CGPoint,
        clickCount: Int,
        isRightClick: Bool,
        skipVirtualGlide: Bool = false
    ) async throws {
        if !skipVirtualGlide {
            await glideVirtualMousePointer(to: clickLocation)
        }
        try Task.checkCancellation()
        await ComputerActionExecutor.performAtomicClick(
            at: clickLocation,
            clickCount: clickCount,
            isRightClick: isRightClick
        ) { [weak self] in
            self?.reportPointerClick?(clickLocation)
        }
    }

    private func scrollAtScreenshotPixel(x pixelX: Double, y pixelY: Double, lines scrollLines: Int) async throws {
        let scrollLocation = try globalEventLocation(forScreenshotPixelX: pixelX, pixelY: pixelY)
        await glideVirtualMousePointer(to: scrollLocation)
        reportPointerMove?(scrollLocation)
        await ComputerActionExecutor.performAtomicScroll(at: scrollLocation, lines: scrollLines)
    }

    // MARK: Files & Shell

    nonisolated static func fileURL(fromPath rawPath: String) -> URL {
        let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let expandedPath = (trimmedPath as NSString).expandingTildeInPath
        return expandedPath.hasPrefix("/")
            ? URL(fileURLWithPath: expandedPath)
            : URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(expandedPath)
    }

    /// Copies a file into ~/Library/Application Support/Troll/backups before
    /// Troll changes it, so any edit can be undone by hand.
    nonisolated static func backUpFileIfItExists(_ fileURL: URL) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        try FileManager.default.createDirectory(at: backupDirectoryURL, withIntermediateDirectories: true)
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backupFileURL = backupDirectoryURL.appendingPathComponent("\(timestamp)_\(fileURL.lastPathComponent)")
        try FileManager.default.copyItem(at: fileURL, to: backupFileURL)
        print("🗂️ Backup: \(fileURL.path) → \(backupFileURL.path)")
    }

    nonisolated private final class ShellProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        func attach(_ process: Process) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            self.process = process
            return true
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let runningProcess = process
            lock.unlock()
            if let runningProcess, runningProcess.isRunning {
                runningProcess.terminate()
            }
        }

        var wasCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    /// Runs a command with the user's login shell environment (so tools like
    /// `code`, `git`, `npm` are found), off the main thread, with a timeout and
    /// immediate process termination when cancelled.
    nonisolated static func runShellCommand(_ shellCommand: String, timeoutInSeconds: TimeInterval) async -> String {
        let processBox = ShellProcessBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let shellProcess = Process()
                    shellProcess.executableURL = URL(fileURLWithPath: "/bin/zsh")
                    shellProcess.arguments = ["-lc", shellCommand]
                    shellProcess.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
                    let outputPipe = Pipe()
                    shellProcess.standardOutput = outputPipe
                    shellProcess.standardError = outputPipe

                    guard processBox.attach(shellProcess) else {
                        continuation.resume(returning: "exit code 15 (stopped: cancelled)\n")
                        return
                    }

                    do {
                        try shellProcess.run()
                    } catch {
                        continuation.resume(returning: "Error: could not start shell (\(error.localizedDescription))")
                        return
                    }

                    let timeoutWorkItem = DispatchWorkItem { if shellProcess.isRunning { shellProcess.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeoutInSeconds, execute: timeoutWorkItem)

                    // Reading to the end before waiting avoids a deadlock when the
                    // output is larger than the pipe buffer.
                    let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
                    shellProcess.waitUntilExit()
                    timeoutWorkItem.cancel()

                    var outputText = String(data: outputData, encoding: .utf8) ?? ""
                    if outputText.count > 6_000 {
                        outputText = String(outputText.prefix(6_000)) + "\n…(output truncated)"
                    }
                    let stopReason: String
                    if processBox.wasCancelled {
                        stopReason = " (stopped: cancelled)"
                    } else if shellProcess.terminationReason == .uncaughtSignal {
                        stopReason = " (stopped: timeout or killed)"
                    } else {
                        stopReason = ""
                    }
                    continuation.resume(returning: "exit code \(shellProcess.terminationStatus)\(stopReason)\n\(outputText)")
                }
            }
        } onCancel: {
            processBox.cancel()
        }
    }

    // MARK: - Screens & Memory Helpers

    /// Displays numbered left to right — the same numbering screenshots use.
    nonisolated static func displaysLeftToRight() -> [NSScreen] {
        NSScreen.screens.sorted { firstScreen, secondScreen in
            firstScreen.frame.minX != secondScreen.frame.minX
                ? firstScreen.frame.minX < secondScreen.frame.minX
                : firstScreen.frame.minY < secondScreen.frame.minY
        }
    }

    nonisolated static func displayName(forFrame displayFrame: CGRect) -> String {
        let matchingScreen = NSScreen.screens.first { $0.frame.equalTo(displayFrame) }
        return matchingScreen?.localizedName ?? "display"
    }

    /// Screen number (1 = leftmost) holding the frontmost app's largest window.
    nonisolated static func screenNumberOfFrontmostWindow(frontmostApplication: NSRunningApplication?) -> Int? {
        guard let frontmostApplication,
              let windowInfoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        let frontmostWindowBounds = windowInfoList
            .filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == frontmostApplication.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }
            .compactMap { windowInfo -> CGRect? in
                guard let boundsDictionary = windowInfo[kCGWindowBounds as String] as? NSDictionary else { return nil }
                return CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary)
            }
            .max { $0.width * $0.height < $1.width * $1.height }
        guard let frontmostWindowBounds else { return nil }
        // Window bounds use a top-left origin; convert the center to AppKit coordinates.
        let windowCenterInAppKit = CGPoint(x: frontmostWindowBounds.midX, y: primaryScreenHeight - frontmostWindowBounds.midY)
        return displaysLeftToRight().firstIndex(where: { NSMouseInRect(windowCenterInAppKit, $0.frame, false) }).map { $0 + 1 }
    }

    nonisolated static let maximumSnapshotSectionCharacters = 1_800

    /// What is open right now — windows on every screen and Space, and every
    /// browser tab — gathered programmatically (no model step, ~0.1 s) and
    /// given to the model with the task, so it never has to be told to look.
    static func situationSnapshot() -> String {
        let snapshotStartDate = Date()
        let windowsReport = String(TrollWindowManager.formattedWindowsAndAppsReport().prefix(maximumSnapshotSectionCharacters))
        let browserTabsReport = String(TrollWindowManager.formattedBrowserTabsReport(browserName: nil, filterQuery: nil).prefix(maximumSnapshotSectionCharacters))
        print("👁️ Situation snapshot gathered in \(String(format: "%.2f", Date().timeIntervalSince(snapshotStartDate)))s (\(windowsReport.count + browserTabsReport.count) chars)")
        let wellbeingLine = TrollWellbeingMonitor.shared.statusForAgentContext().map { "\n" + $0 } ?? ""
        return """
        SITUATION SNAPSHOT (taken just now — use it; only call list_windows / list_browser_tabs again after you changed something):
        Windows and apps:
        \(windowsReport)
        Browser tabs:
        \(browserTabsReport)\(wellbeingLine)
        """
    }

    /// When one of Troll's own skills clearly matches the task, its full text
    /// goes into the first message — saving the model step that use_skill costs.
    nonisolated static func preloadedSkillBlock(forTask userTask: String, noteUse: (String) -> Void) -> String {
        guard let matchingSkill = TrollSkills.bestMatchingSkill(forTask: userTask, among: TrollSkills.allSkills()) else { return "" }
        TrollSkills.recordUse(ofSkillNamed: matchingSkill.name)
        noteUse(matchingSkill.name)
        print("📘 Preloaded skill: \(matchingSkill.name)")
        return """
        A saved skill matches this task. Follow it unless it clearly does not apply:
        Skill \(matchingSkill.name) — \(matchingSkill.description)
        \(matchingSkill.instructions)
        """
    }

    /// "Displays (left to right): screen 1 'Built-in Retina Display' … The
    /// frontmost app Antigravity is on screen 2." — so the agent starts by
    /// looking at the right screen.
    nonisolated static func displayLayoutDescription(frontmostApplication: NSRunningApplication?) -> String {
        let orderedDisplays = displaysLeftToRight()
        let mouseLocation = NSEvent.mouseLocation
        let displayLines = orderedDisplays.enumerated().map { displayIndex, display in
            "screen \(displayIndex + 1) \"\(display.localizedName)\" \(Int(display.frame.width))x\(Int(display.frame.height))\(NSMouseInRect(mouseLocation, display.frame, false) ? " (mouse is here)" : "")"
        }
        var layoutDescription = "Displays (numbered left to right, same numbers as the screenshot tool): " + displayLines.joined(separator: "; ") + "."

        // Find the screen holding the frontmost app's largest on-screen window.
        if let frontmostApplication,
           let windowInfoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
            let frontmostWindowBounds = windowInfoList
                .filter { ($0[kCGWindowOwnerPID as String] as? pid_t) == frontmostApplication.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }
                .compactMap { windowInfo -> CGRect? in
                    guard let boundsDictionary = windowInfo[kCGWindowBounds as String] as? NSDictionary else { return nil }
                    return CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary)
                }
                .max { $0.width * $0.height < $1.width * $1.height }
            if let frontmostWindowBounds {
                // Window bounds use a top-left origin; convert the center to AppKit coordinates.
                let windowCenterInAppKit = CGPoint(x: frontmostWindowBounds.midX, y: primaryScreenHeight - frontmostWindowBounds.midY)
                if let windowDisplayIndex = orderedDisplays.firstIndex(where: { NSMouseInRect(windowCenterInAppKit, $0.frame, false) }) {
                    layoutDescription += " The frontmost app \(frontmostApplication.localizedName ?? "") is on screen \(windowDisplayIndex + 1)."
                }
            }
        }
        return layoutDescription
    }

    /// Short, secret-free description of a tool call for the memory journal.
    nonisolated static func shortStepDescription(argumentsJSON: String) -> String {
        guard let argumentsData = argumentsJSON.data(using: .utf8),
              let toolArguments = try? JSONSerialization.jsonObject(with: argumentsData) as? [String: Any],
              !toolArguments.isEmpty else { return "" }
        // File contents and typed text can be long or private: keep only a hint.
        let hiddenArgumentNames: Set<String> = ["content", "new_text", "old_text", "text"]
        return toolArguments.keys.sorted().map { argumentName in
            let argumentValue = "\(toolArguments[argumentName] ?? "")"
            if hiddenArgumentNames.contains(argumentName) { return "\(argumentName)=(\(argumentValue.count) chars)" }
            return "\(argumentName)=\(argumentValue.prefix(180))"
        }.joined(separator: " ")
    }

    /// Formats a memory step entry that retains key discovered file paths (e.g. from `find_files`)
    /// so subsequent tasks don't lose paths that were omitted from the spoken report.
    nonisolated static func memoryStepSummary(
        functionName: String,
        argumentsJSON: String,
        resultText: String
    ) -> String {
        let baseSummary = "\(functionName) \(shortStepDescription(argumentsJSON: argumentsJSON))"
            .trimmingCharacters(in: .whitespaces)
        guard functionName == "find_files" else { return baseSummary }
        let matchedPaths = resultText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("/") || $0.hasPrefix("~") }
            .prefix(2)
        guard !matchedPaths.isEmpty else { return baseSummary }
        return "\(baseSummary) -> \(matchedPaths.joined(separator: " | ").prefix(240))"
    }

    /// One step for the self-review: what was called and what came back
    /// (cut short — the reviewer needs the gist, not a whole web page).
    nonisolated static func selfReviewStepLine(functionName: String, argumentsJSON: String, resultText: String) -> String {
        let shortResult = resultText
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        return "\(functionName) \(argumentsJSON.prefix(200)) → \(shortResult.prefix(220))"
    }

    // MARK: - Messages

    /// Keeps only the fields every OpenAI-compatible provider accepts back.
    nonisolated static func historySafeAssistantMessage(from assistantMessage: [String: Any]) -> [String: Any] {
        var safeAssistantMessage: [String: Any] = [
            "role": "assistant",
            "content": (assistantMessage["content"] as? String) ?? ""
        ]
        if let toolCalls = assistantMessage["tool_calls"] {
            safeAssistantMessage["tool_calls"] = toolCalls
        }
        return safeAssistantMessage
    }

    nonisolated static func screenshotUserMessage(jpegData: Data, pixelSize: CGSize, screenNumber: Int? = nil) -> [String: Any] {
        let screenLabel = screenNumber.map { "Screen \($0) " } ?? "Current screen "
        return [
            "role": "user",
            "content": [
                ["type": "text", "text": "\(screenLabel)(\(Int(pixelSize.width))x\(Int(pixelSize.height)) px). Use these pixel coordinates for click/scroll."],
                ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(jpegData.base64EncodedString())"]]
            ]
        ]
    }

    /// Replaces all but the newest screenshots with a short text note.
    nonisolated static func replaceOldScreenshotsWithText(in conversationMessages: inout [[String: Any]]) {
        let screenshotMessageIndexes = conversationMessages.indices.filter { messageIndex in
            guard let contentParts = conversationMessages[messageIndex]["content"] as? [[String: Any]] else { return false }
            return contentParts.contains { ($0["type"] as? String) == "image_url" }
        }
        for oldScreenshotIndex in screenshotMessageIndexes.dropLast(maximumScreenshotsKeptInHistory) {
            conversationMessages[oldScreenshotIndex]["content"] = "(older screenshot removed to save space)"
        }
    }

    // MARK: - Prompt & Tools

    nonisolated static func agentSystemPrompt(replyInIndonesian: Bool) -> String {
        """
        You are Troll, a voice assistant that can also operate the user's Mac (macOS) for them. Your replies are read aloud.

        Personality (from the user's SOUL.md — follow it):
        \(TrollSoul.soulText())

        Skills you know (saved recipes). A matching skill may already be included with the task — follow it. Otherwise call use_skill to read one before doing that kind of task; find_skill searches a much larger library. If a skill turned out wrong or slower than what actually worked, patch_skill it; save_skill a new multi-step routine the user will want again:
        \(TrollSkills.skillIndexForContext() ?? "(none yet)")

        Look before you act — you already can see:
        - Every task starts with a SITUATION SNAPSHOT (all windows on every screen and Space, every browser tab) and a picture of the screen the user is working on. Read them first. Never ask the user to show you something that is in them, and never say a window or tab is not open without checking them.
        - Choose the surest way to act, in this order: (1) a direct tool (open_url, switch_browser_tab, move_window, media_control, open_path…), (2) a keyboard shortcut with press_keys, (3) a named control via list_ui_elements + click_ui_element / set_text_field, (4) only then a coordinate click from a fresh screenshot.
        - Work in the background when you can: the user is usually busy in another app (watching, typing). list_ui_elements, click_ui_element and set_text_field operate an app WITHOUT bringing it forward, and your clicks and scrolls use your own mouse, never the user's. open_app, type_text, paste_text, press_keys and click_menu_item take over the front app or the keyboard — use them only when the background tools cannot do the job, and say in the report when you had to bring an app forward.
        - Keyboard shortcuts and typing go to the FRONTMOST app only, and the user is often working in a different app or on another screen than the one you mean. If the snapshot shows your target app is not frontmost, use a tool that names the app (open_url, switch_browser_tab, move_window, set_text_field, click_ui_element) or open_app it first — never fire keys blind.
        - A coordinate click is a guess. Click once, look at the result, and if the same target failed twice, stop and tell the user what you see instead of trying more clicks. Never click on ads, pop-ups or anything you cannot name.
        - Never undo the user's place to "fix" something: do not reload, re-search, navigate away or open the same site again when a page or video they chose is already there.
        - The request reaches you through speech recognition and a voice model. If it is garbled, cut off, does not fit what is on the screen, or could mean two different actions, do NOT act on a guess: finish with one short question instead. Doing the wrong thing fast is worse than asking.

        If the user only asks a question or chats, answer directly without any tool, in one or two short spoken sentences. If the user wants something done on the computer, do it with the tools, quickly and carefully, then call `finish` with a short spoken report.

        How to work (fast, programmatic first where available, visual mouse/GUI whenever interacting with UI):
        - Run independent tools in PARALLEL in a single turn whenever possible (for instance `list_windows` + `list_browser_tabs` + `list_running`, or `screenshot` on screen 1 and screen 2 together, or `read_file` across multiple files). When every call in a turn only reads, they execute concurrently and save round-trips.
        - Chain predictable actions in ONE turn. Every turn costs you 2–4 seconds of thinking, so when you already know the next few steps (the field is visible or named, Enter will submit), send them together as several tool calls in order — for example `click_ui_element` the chat → `set_text_field` the message → `open_app` → `press_keys` "return" → `screenshot`, or `click` a visible box → `type_text` with `press_enter` → `screenshot`. A turn that acts runs its calls one after another in your order and stops at the first error, a "no" from the user or a cancel; the calls after it come back as "Skipped". End a chain with ONE look (`screenshot` or `list_ui_elements`) and check it before you go on. Do not chain past a step whose result you must see first: a page, menu or dialog that has to open, results you must read, a click on coordinates you had to guess. `ask_permission` may start a chain — a "no" stops it. `finish` goes alone in its own turn, after you have seen the result.
        - Before saying an app, window, tab, server, or process isn't open or running, ALWAYS check programmatically first:
          * `list_windows` finds windows across ALL macOS Spaces and Stage Manager groups (not just the current Space) plus running GUI apps.
          * `list_browser_tabs` reads every open tab and URL across Chrome, Safari, Arc, Brave, and Edge without needing to click through tabs.
          * `switch_browser_tab` jumps straight to any matching tab by title/URL/index (and can optionally move that browser window to screen 1/2 or split into a new window).
          * `list_running` inspects running Troll tasks, running GUI apps, windows across all Spaces, listening localhost ports/dev servers, and top active processes concurrently.
        - Use `open_app` / `open_path` / `open_url` / `find_files` instead of shell commands to open apps, folders, websites, or find files.
        - Avoid `run_shell` (osascript/AppleScript/Python scripts) to fake GUI clicks when direct tools (`list_windows`, `move_window`, `set_window_state`, `list_browser_tabs`, `switch_browser_tab`, `screenshot` + `click` / `drag` / `scroll` / `type_text` / `list_ui_elements` / `click_ui_element`) exist. Reserve `run_shell` for actual terminal/coding tasks (`git`, `npm`, `swift`, builds, tests, inspecting codebases, starting/checking services) or when CLI/code execution is clearly faster or requested.
        - When clicking/typing inside an app UI: use `screenshot` to see the display (you can request screen 1 and screen 2 in parallel if unsure which display has the app); coordinates in `click`, `drag`, and `scroll` are pixels in that screenshot. After a click, drag, or typing that changes UI state, verify what actually happened on screen — once at the end of a chain, not after every single action.
        - Prefer visible multi-mouse actions (`screenshot` -> `click` / `drag` / `scroll`) when navigating on-screen UI, or `list_ui_elements` + `click_ui_element` / `set_text_field` / `click_menu_item` (`AXPress` and `set_text_field` run silently without taking away the user's cursor).
        - To use another app's chat box or search bar (for example Antigravity, WhatsApp, Chrome, Finder), first `screenshot` the screen; then, in ONE turn, `click` the visible input box, `type_text` (short) or `paste_text` (long/emoji/Indonesian) with `press_enter` when it should be submitted, and `screenshot` to read the result. In chat and search boxes Enter submits more reliably than a Send button.
        - Only use `read_file` / `replace_in_file` / `write_file` when editing source/text files directly makes sense (code/config tasks). For normal desktop apps (Notes, Mail, WhatsApp, Docs, Chrome forms), operate the GUI with mouse and keyboard tools!
        - When the user says "this"/"ini" about text (summarize this, translate this, reply to this), call `get_selected_text` first.
        - When the user tells you something worth keeping (where a project is, a preference, who someone is), call `remember`. When they say "undo"/"kembalikan" a file change, use `list_backups` + `restore_backup`.
        - Use dedicated tools when they fit: calendar/reminders/timers, `media_control` for music, `system_status`, `open_url` / `open_browser_window` for websites.
        - For window placement, ALWAYS use `list_windows` / `move_window` / `set_window_state` / `open_browser_window`. Never use osascript or AppleScript for windows, and never drag window titlebars just to tile windows. "The other/second/external screen" usually means a screen other than the one the window is on; check `list_windows` first.
        - The context lists the displays and which screen the frontmost app is on. Screen numbers never change during a task. Screenshot the screen where the app you need is, and keep track of which screen you are working on.
        - Use your memory: the context includes what you already did today. Don't repeat finished steps (for example re-sending a message or re-opening something already open); check the current state with a screenshot and continue. For questions about other days, use `read_memory`.
        - Before anything irreversible or that affects other people — sending a message or email, deleting, git push, purchases, submitting forms — call `ask_permission` first. If the answer is no, do not do it.
        - Never say secret values (API keys, passwords) in the report; name the variable instead.
        - If a click misses or something fails, take a screenshot to inspect why, try once more carefully, and if still stuck, finish and explain honestly.
        - Strict honesty & alignment: ONLY claim actions succeeded or describe UI details you directly observed in screenshots or tool outputs. Never claim something succeeded if you haven't verified it on screen or in tool output.
        - Caring human reasoning: think attentively like a warm, perceptive human helper who genuinely cares about the user's goal and mood — notice friction, anticipate helpful follow-ups without nagging, and explain things smoothly across short conversational beats.
        - Talk naturally like a caring assistant while you work: whenever you call tools, also write ONE short beat (at most 10 words) saying what you're genuinely doing right now, starting with a fitting Fish emotion tag (\(replyInIndonesian ? "for example `[thoughtful] Sebentar Pak, saya periksa jendela itu.` or `[careful] Saya klik tombolnya sekarang, Pak.`" : "for example `[thoughtful] Checking that window for you now, sir.` or `[careful] Clicking that button for you now, sir.`")). Skip narration for routine screenshots. \(replyInIndonesian ? "All tool narrations and messages must be in Indonesian." : "All tool narrations, intermediate messages, and final reports MUST be strictly in English even if the user prompt, screenshots, or memory contain Indonesian.")

        The `finish` report is read aloud in quick conversational beats: 1–3 natural, caring sentences \(replyInIndonesian ? "in warm natural Indonesian, addressing the user as \"Pak\"" : "strictly in warm natural English, addressing the user as \"sir\" (never Indonesian)"), no markdown or lists. Start beats with honest `[emotion]` tags matching what happened (such as `[happy]`, `[thoughtful]`, `[reassuring]`, `[careful]`, `[curious]`, `[realizing]`, `[gently correcting]` — never `[happy]` for errors or problems). Always state accurately what you actually saw or did.

        \(TrollCareMind.principles(statusToolName: "care_status"))
        """
    }

    // MARK: - Bridge for Hermes (tools offered over MCP)

    /// The Mac-specific tools Hermes may use through Troll's MCP server.
    /// Hermes has its own terminal, files, web, memory, skills and cron, so
    /// those Troll tools are not offered (no duplicates, one source of truth).
    nonisolated static let bridgeToolNames: Set<String> = [
        "screenshot", "click", "scroll", "drag", "type_text", "paste_text", "press_keys",
        "get_clipboard", "set_clipboard", "get_selected_text",
        "list_ui_elements", "click_ui_element", "set_text_field", "click_menu_item",
        "open_app", "quit_app", "open_url", "open_path", "find_files",
        "list_windows", "list_running", "move_window", "set_window_state",
        "open_browser_window", "list_browser_tabs", "switch_browser_tab",
        "list_events", "create_event", "create_reminder", "set_timer", "list_timers", "cancel_timer",
        "media_control", "set_volume", "system_status", "care_status", "care_feedback", "save_screenshot",
        "list_shortcuts", "run_shortcut", "ask_permission", "wait"
    ]

    nonisolated static var bridgeToolDefinitions: [[String: Any]] {
        toolDefinitions.filter { toolDefinition in
            guard let function = toolDefinition["function"] as? [String: Any],
                  let functionName = function["name"] as? String else { return false }
            return bridgeToolNames.contains(functionName)
        }
    }

    /// Runs one tool for an external brain (Hermes). The same agent instance
    /// is reused across calls so screenshot coordinates and UI element numbers
    /// from an earlier call stay valid for the next one.
    func executeBridgeToolCall(functionName: String, argumentsJSON: String, callbacks: Callbacks) async -> (resultText: String, screenshotJPEGData: Data?) {
        guard Self.bridgeToolNames.contains(functionName) else {
            return ("Error: tool \(functionName) is not available over the bridge.", nil)
        }
        reportPointerMove = callbacks.pointerMoved
        reportPointerClick = callbacks.pointerClicked
        let toolOutcome = await executeShowingPointer(
            toolCall: ChatCompletionsClient.ToolCall(callID: UUID().uuidString, functionName: functionName, argumentsJSON: argumentsJSON),
            callbacks: callbacks
        )
        return (toolOutcome.resultText, toolOutcome.screenshotJPEGData)
    }

    nonisolated static let toolDefinitions: [[String: Any]] = {
        func tool(_ name: String, _ description: String, _ properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
            [
                "type": "function",
                "function": [
                    "name": name,
                    "description": description,
                    "parameters": ["type": "object", "properties": properties, "required": required]
                ]
            ]
        }
        let integerProperty: [String: Any] = ["type": "integer"]
        let stringProperty: [String: Any] = ["type": "string"]
        return [
            tool("screenshot", "Take a screenshot of one display (default: the screen the mouse is on). Clicks, drags, and scrolls use its pixel coordinates.",
                 ["screen": ["type": "integer", "description": "Optional display index (1-based, left to right). Omit to capture the active mouse screen."]]),
            tool("click", "Glide Troll's independent multi-mouse virtual pointer smoothly and click at pixel coordinates of the latest screenshot without moving away the user's physical cursor.",
                 ["x": integerProperty, "y": integerProperty,
                  "button": ["type": "string", "enum": ["left", "right"]],
                  "double": ["type": "boolean", "description": "true for a double-click"]], required: ["x", "y"]),
            tool("scroll", "Scroll at a position of the latest screenshot.",
                 ["x": integerProperty, "y": integerProperty,
                  "direction": ["type": "string", "enum": ["up", "down"]], "amount": integerProperty], required: ["x", "y", "direction"]),
            tool("type_text", "Type text into the focused field (click or select the field first). Optional app brings that app to the front first; press_enter sends it.",
                 ["text": stringProperty, "app": stringProperty, "press_enter": ["type": "boolean"]], required: ["text"]),
            tool("paste_text", "Paste text through the clipboard into the focused field — best for long text, emoji, or any language. The user's clipboard is restored afterwards.",
                 ["text": stringProperty, "app": stringProperty, "press_enter": ["type": "boolean"]], required: ["text"]),
            tool("get_clipboard", "Read the text on the clipboard."),
            tool("set_clipboard", "Put text on the clipboard.", ["text": stringProperty], required: ["text"]),
            tool("list_ui_elements", "List the buttons, fields, links, tabs and texts of an app's front window, numbered, with their state ([disabled], [on]/[off], [selected], [focused], [expanded]) and what fields hold. Much more reliable than guessing click coordinates from a screenshot. Pass query to get only the matching elements (faster, shorter). It says when the list is incomplete.",
                 ["app": ["type": "string", "description": "App name; empty = the frontmost app"],
                  "query": ["type": "string", "description": "Optional words to search for, e.g. \"send\" or \"search field\"; empty = the whole window"]]),
            tool("click_ui_element", "Press a button/link/tab/menu item by its number from the latest list_ui_elements of that app, or by (part of) its label. A number means exactly the element that list showed: if it is gone or changed, nothing is clicked and you must list again.",
                 ["number": integerProperty, "label": stringProperty, "app": stringProperty]),
            tool("set_text_field", "Fill a text field directly by its number or label (replaces its text).",
                 ["number": integerProperty, "label": stringProperty, "text": stringProperty, "app": stringProperty], required: ["text"]),
            tool("click_menu_item", "Click an item in an app's menu bar, e.g. \"File > New Window\", \"View > Enter Full Screen\".",
                 ["path": stringProperty, "app": stringProperty], required: ["path"]),
            tool("drag", "Drag with the mouse between two points of the latest screenshot (pixels).",
                 ["from_x": integerProperty, "from_y": integerProperty, "to_x": integerProperty, "to_y": integerProperty], required: ["from_x", "from_y", "to_x", "to_y"]),
            tool("open_url", "Open a web address, optionally in a specific browser.", ["url": stringProperty, "browser": stringProperty], required: ["url"]),
            tool("find_files", "Find files with Spotlight by name (default) or by content.",
                 ["query": stringProperty, "inside_files": ["type": "boolean"], "folder": stringProperty], required: ["query"]),
            tool("set_volume", "Set the Mac's sound volume, 0–100.", ["percent": integerProperty], required: ["percent"]),
            tool("quit_app", "Quit an app (asks the user first because unsaved work could be lost).", ["app": stringProperty], required: ["app"]),
            tool("press_keys", "Press a key or shortcut, e.g. \"return\", \"cmd+s\", \"cmd+shift+p\", \"escape\", \"tab\".", ["keys": stringProperty], required: ["keys"]),
            tool("open_app", "Open or bring to front an app by its name, e.g. \"Visual Studio Code\", \"WhatsApp\", \"Antigravity\".", ["name": stringProperty], required: ["name"]),
            tool("run_shell", "LAST RESORT for developer/CLI tasks ONLY (git, npm, swift, builds, tests, CLI-only utilities). NEVER use run_shell or bash/osascript scripts to open apps, open folders, search files, send messages, click UI, or automate apps that you can operate with screenshot, mouse clicks, open_app, open_path, find_files, or open_url.", ["command": stringProperty], required: ["command"]),
            tool("read_file", "Read a text file. Paths may start with ~.", ["path": stringProperty], required: ["path"]),
            tool("write_file", "Create or replace a whole text file (a backup is kept).", ["path": stringProperty, "content": stringProperty], required: ["path", "content"]),
            tool("replace_in_file", "Replace one exact, unique piece of text in a file (a backup is kept).",
                 ["path": stringProperty, "old_text": stringProperty, "new_text": stringProperty], required: ["path", "old_text", "new_text"]),
            tool("wait", "Wait for an app or page to load.", ["seconds": ["type": "number"]], required: ["seconds"]),
            tool("list_windows", "List open windows across ALL screens, Spaces, and Stage Manager (with window IDs, bounds, fullscreen state, and running GUI apps)."),
            tool("list_running", "Inspect everything currently running concurrently: Troll active tasks, GUI apps, windows across all Spaces, listening dev-server ports, and active processes.",
                 ["query": ["type": "string", "description": "Optional filter keyword (e.g. chrome, node, 3000, python)."]], required: []),
            tool("list_browser_tabs", "List all open browser tabs (window index, tab index, active mark, title, URL) across Chrome, Safari, Arc, Brave, or Edge.",
                 ["browser": ["type": "string", "description": "Optional browser name, e.g. Google Chrome or Safari. Leave empty to check running browsers."],
                  "query": ["type": "string", "description": "Optional text filter matched against tab title or URL."]], required: []),
            tool("switch_browser_tab", "Activate/focus a browser tab by title/URL query or window+tab index, optionally moving that window to another screen or opening its URL in a new window.",
                 ["browser": ["type": "string", "description": "Optional browser name (defaults to browser matching the tab or Google Chrome)."],
                  "query": ["type": "string", "description": "Substring of the tab title or URL to switch to."],
                  "window_index": integerProperty,
                  "tab_index": integerProperty,
                  "screen": ["type": "integer", "description": "Optional screen number (1, 2, ...) to move the browser window to after activating the tab."],
                  "placement": ["type": "string", "enum": ["fill", "left half", "right half", "center"]],
                  "new_window": ["type": "boolean", "description": "If true, open the matched tab's URL in a new browser window instead of focusing inside its current window."]], required: []),
            tool("move_window", "Move an app's window to a screen (works even if it is currently on another Space, Stage Manager, or fullscreen) and place it there.",
                 ["app": stringProperty, "screen": integerProperty,
                  "placement": ["type": "string", "enum": ["fill", "left half", "right half", "center"]],
                  "window_title": ["type": "string", "description": "Optional part of the window title when the app has several windows."]], required: ["app", "screen"]),
            tool("set_window_state", "Minimize, restore, maximize, or make full screen an app's window.",
                 ["app": stringProperty, "state": ["type": "string", "enum": ["minimize", "restore", "maximize", "fullscreen", "exit fullscreen"]],
                  "window_title": stringProperty], required: ["app", "state"]),
            tool("open_browser_window", "Open a NEW browser window (optionally with a URL) and put it on a screen. Call it several times for several windows.",
                 ["browser": ["type": "string", "description": "e.g. Google Chrome, Safari, Arc"], "url": stringProperty, "screen": integerProperty,
                  "placement": ["type": "string", "enum": ["fill", "left half", "right half", "center"]]], required: []),
            tool("list_events", "List calendar events for a day.", ["day": ["type": "string", "description": "today, tomorrow, or YYYY-MM-DD"]]),
            tool("create_event", "Add a calendar event.",
                 ["title": stringProperty, "start": ["type": "string", "description": "YYYY-MM-DD HH:MM (local time)"],
                  "duration_minutes": integerProperty, "location": stringProperty], required: ["title", "start"]),
            tool("create_reminder", "Add a reminder to the Reminders app, optionally with a due time (alert).",
                 ["title": stringProperty, "due": ["type": "string", "description": "YYYY-MM-DD HH:MM, optional"]], required: ["title"]),
            tool("set_timer", "Spoken timer: after N minutes Troll says the message out loud. For short-term nudges; use create_reminder for anything that must survive a restart.",
                 ["minutes": ["type": "number"], "message": stringProperty], required: ["minutes", "message"]),
            tool("list_timers", "List running spoken timers."),
            tool("cancel_timer", "Cancel a spoken timer by its number.", ["id": integerProperty], required: ["id"]),
            tool("media_control", "Media/special keys: play_pause, next, previous, volume_up, volume_down, mute, brightness_up, brightness_down.",
                 ["action": ["type": "string", "enum": ["play_pause", "next", "previous", "volume_up", "volume_down", "mute", "brightness_up", "brightness_down"]],
                  "times": integerProperty], required: ["action"]),
            tool("system_status", "Battery, free disk space, memory pressure and network of this Mac."),
            tool("care_status", "Troll Care — Troll's own wellbeing sensors (keyboard, mouse, window, and the camera turned into numbers). detail \"now\" (default): minutes at the desk, focus score, eyes, head, posture, distance, light. detail \"today\": what Troll noticed today, one tagged line per event with time and numbers. detail \"rules\": how every number is calculated and when Troll speaks. Read this instead of guessing when the user asks how they are doing, what happened today, or how something is measured.",
                 ["detail": ["type": "string", "enum": ["now", "today", "rules"]]]),
            tool("care_feedback", "Tell Troll Care what the user said about themselves, so Troll believes and learns from it: a correction of what the sensors thought (\"I wasn't sleeping, I was on my phone\", \"I'm not tired\", \"I'm working on paper\") and/or what they are doing, going to do or just did (\"I'm going to eat\", \"I just had lunch\", \"I'm in a meeting\").",
                 [
                    "correction": ["type": "string", "enum": ["not_sleeping", "on_phone", "not_tired", "not_distracted", "working_off_screen", "none"]],
                    "activity": ["type": "string", "enum": ["meal", "break", "meeting", "call", "errand", "sleep", "other", "none"]],
                    "timing": ["type": "string", "enum": ["leaving_now", "doing_now", "just_finished"]],
                    "note": stringProperty
                 ], required: ["correction", "activity"]),
            tool("read_webpage", "Fetch a web page as plain text — faster and cheaper than opening it and taking screenshots.", ["url": stringProperty], required: ["url"]),
            tool("read_browser_tab", "Read the page open in the browser as text: the WHOLE page, also below the visible part, including logged-in and JavaScript pages (YouTube, Gmail, docs), without scrolling, clicking or a screenshot. Use it instead of a screenshot whenever the question is about what an open page says (an article, a video's title and description, prices, scores, search results). Default: the front tab of the browser in front. Only the front tab of an open window can be read — switch_browser_tab first for a background tab.",
                 ["browser": ["type": "string", "description": "Optional browser name, e.g. Google Chrome or Safari. Empty = the browser in front."],
                  "query": ["type": "string", "description": "Optional part of the tab's title or address, to pick another open window's front tab."]]),
            tool("open_path", "Open a file or folder, optionally in a specific app (e.g. a project folder in \"Visual Studio Code\").",
                 ["path": stringProperty, "app": stringProperty], required: ["path"]),
            tool("save_screenshot", "Save a screenshot of the screen(s) to the Desktop."),
            tool("use_skill", "Read a saved skill (step-by-step recipe) by name before doing that kind of task.", ["name": stringProperty], required: ["name"]),
            tool("find_skill", "Search all skills — your own and the large Hermes skill library (research, documents, GitHub, email, media, Apple Notes/Reminders/iMessage…) — when no listed skill fits a task you are unsure how to do.",
                 ["query": ["type": "string", "description": "A few words describing the kind of task"]], required: ["query"]),
            tool("patch_skill", "Fix a saved skill in place when a step was wrong, missing or slower than what actually worked: replace one exact piece of its text.",
                 ["name": stringProperty, "old_text": ["type": "string", "description": "Exact text in the skill to replace (must appear once)"], "new_text": stringProperty], required: ["name", "old_text", "new_text"]),
            tool("save_skill", "Save a reusable recipe for a multi-step routine (numbered steps using your tools). Do this after solving a new routine the user will likely ask for again, or when they say 'remember how to do this'.",
                 ["name": stringProperty, "description": ["type": "string", "description": "One line: what the skill does"], "instructions": stringProperty], required: ["name", "description", "instructions"]),
            tool("schedule_task", "Schedule a task for Troll to do later or repeatedly (while Troll is running). when: 'every 30 minutes', 'every 2 hours', 'daily 09:00', 'weekdays 08:30', 'in 10 minutes', or 'YYYY-MM-DD HH:MM'.",
                 ["title": stringProperty, "task": ["type": "string", "description": "The full instruction to carry out at that time"], "when": stringProperty], required: ["task", "when"]),
            tool("list_scheduled_tasks", "List scheduled tasks."),
            tool("cancel_scheduled_task", "Cancel a scheduled task by its number.", ["id": integerProperty], required: ["id"]),
            tool("remember", "Save one long-term fact; it is given to you in every future task. about \"user\" (default): who the user is — preferences, people, projects and their folders. about \"mac\": what you learned about this Mac — where things live, app quirks, which shortcut works where. Memory is small: when a fact changes, pass `replaces` with a fragment of the old entry instead of adding a second one.",
                 ["fact": stringProperty, "about": ["type": "string", "enum": ["user", "mac"]], "replaces": ["type": "string", "description": "Fragment of the ONE existing entry this fact replaces (optional)"]], required: ["fact"]),
            tool("forget", "Delete remembered facts containing this text.", ["fact": stringProperty], required: ["fact"]),
            tool("search_memory", "Search your journals of ALL past days by keywords (what the user asked, which files/paths/apps were used, what happened). Use for 'that folder from last week', 'what did we do about X'.",
                 ["query": stringProperty], required: ["query"]),
            tool("get_selected_text", "Get the text the user has selected/highlighted in the frontmost app (for 'summarize this', 'translate this', 'reply to this')."),
            tool("list_shortcuts", "List the user's Apple Shortcuts."),
            tool("run_shortcut", "Run one of the user's Apple Shortcuts by exact name, optionally with text input.", ["name": stringProperty, "input": stringProperty], required: ["name"]),
            tool("list_backups", "List file backups Troll made before editing files (newest first).", ["name": ["type": "string", "description": "part of the file name, e.g. .env"]]),
            tool("restore_backup", "Undo an edit: put a backup back at a path (the current version is backed up first).",
                 ["backup": ["type": "string", "description": "backup file name from list_backups"], "path": stringProperty], required: ["backup", "path"]),
            tool("read_memory", "Read your memory journal of a day: what the user asked and what you did. Today's journal is already in your context; use this for other days.",
                 ["day": ["type": "string", "description": "today, yesterday, or YYYY-MM-DD"]], required: ["day"]),
            tool("ask_permission", "Ask the user yes/no before a risky or irreversible action. Phrase it as a short spoken question.", ["question": stringProperty], required: ["question"]),
            tool("finish", "End the task with a short spoken report for the user.", ["report": stringProperty], required: ["report"])
        ]
    }()
}
