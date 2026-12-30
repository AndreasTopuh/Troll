//
//  HermesBrainClient.swift
//  leanring-buddy
//
//  Lets Hermes Agent (~/AG3NT/hermes-agent) be Troll's thinking brain.
//  Hermes runs as a local gateway with an OpenAI-compatible API server on
//  127.0.0.1:8642; it plans the task and drives the Mac through Troll's own
//  Swift tools, which Troll exposes back to it over MCP (TrollMCPServer).
//
//  Keys come from ~/.hermes/.env at runtime and are never compiled in:
//    API_SERVER_KEY   – Bearer token for the Hermes API server
//    TROLL_MCP_TOKEN  – Bearer token Hermes sends to Troll's MCP server
//
//  When Hermes is not installed or does not come up, callers fall back to
//  Troll's built-in agent (TrollAgent), so Troll never loses its brain.
//

import Foundation

@MainActor
final class HermesBrainClient {
    static let shared = HermesBrainClient()

    static let hermesHomeDirectoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes")
    static let hermesExecutableURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("AG3NT/hermes-agent/.venv/bin/hermes")
    static let gatewayLogFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Troll/hermes-gateway.log")
    static let apiServerBaseURL = URL(string: "http://127.0.0.1:8642/v1")!

    /// Hermes plans, browses and calls many tools; long tasks can take minutes.
    static let taskTimeoutSeconds: TimeInterval = 600
    static let gatewayStartupWaitSeconds: TimeInterval = 60

    enum HermesBrainError: LocalizedError {
        case notConfigured
        case gatewayDidNotStart
        case badResponse(statusCode: Int, detail: String)

        var errorDescription: String? {
            switch self {
            case .notConfigured: return "Hermes is not set up (API_SERVER_KEY missing in ~/.hermes/.env)."
            case .gatewayDidNotStart: return "The Hermes gateway did not start."
            case .badResponse(let statusCode, let detail): return "Hermes answered \(statusCode): \(detail)"
            }
        }
    }

    /// Opt-in (UserDefaults `trollUseHermesBrain`, default OFF). Troll's own
    /// Swift brain now has Hermes' learning loop built in and is much faster
    /// (no 12K-token prompt, no Python process), so the external Hermes
    /// process is only used when the user turns it on:
    ///   defaults write <bundle id> trollUseHermesBrain -bool true
    static let isEnabledDefaultsKey = "trollUseHermesBrain"
    var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.isEnabledDefaultsKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: Self.isEnabledDefaultsKey) }
    }

    /// One Hermes session per "Hi Troll" conversation, so follow-ups like
    /// "close it again" keep their context. Reset when the conversation ends.
    private(set) var currentSessionID = HermesBrainClient.makeSessionID()

    private var runningTaskCount = 0
    private var gatewayProcess: Process?
    private var gatewayStartupTask: Task<Bool, Never>?

    private let urlSession: URLSession = {
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.timeoutIntervalForRequest = HermesBrainClient.taskTimeoutSeconds
        sessionConfiguration.timeoutIntervalForResource = HermesBrainClient.taskTimeoutSeconds
        return URLSession(configuration: sessionConfiguration)
    }()

    // MARK: Configuration

    private static func hermesEnvironmentValues() -> [String: String] {
        let environmentFileURL = hermesHomeDirectoryURL.appendingPathComponent(".env")
        let environmentFileText = (try? String(contentsOf: environmentFileURL, encoding: .utf8)) ?? ""
        return FishAudioTTSClient.parseEnvironmentFile(environmentFileText)
    }

    var apiServerKey: String { Self.hermesEnvironmentValues()["API_SERVER_KEY"] ?? "" }
    var trollMCPToken: String { Self.hermesEnvironmentValues()["TROLL_MCP_TOKEN"] ?? "" }

    /// Installed and configured: the venv binary exists and both tokens are set.
    var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: Self.hermesExecutableURL.path)
            && !apiServerKey.isEmpty && !trollMCPToken.isEmpty
    }

    func startNewSession() {
        currentSessionID = Self.makeSessionID()
    }

    private static func makeSessionID() -> String {
        "troll-\(UUID().uuidString.prefix(8).lowercased())"
    }

    // MARK: Gateway lifecycle

    func isGatewayReachable() async -> Bool {
        let apiServerKey = apiServerKey
        guard !apiServerKey.isEmpty else { return false }
        var modelsRequest = URLRequest(url: Self.apiServerBaseURL.appendingPathComponent("models"))
        modelsRequest.timeoutInterval = 3
        modelsRequest.setValue("Bearer \(apiServerKey)", forHTTPHeaderField: "Authorization")
        guard let (_, urlResponse) = try? await urlSession.data(for: modelsRequest),
              let httpResponse = urlResponse as? HTTPURLResponse else { return false }
        return httpResponse.statusCode == 200
    }

    /// Starts `hermes gateway run` if it is not already up, then waits for
    /// its API server. Concurrent callers share one startup attempt.
    @discardableResult
    func ensureGatewayRunning() async -> Bool {
        guard isEnabled, isInstalled else { return false }
        if await isGatewayReachable() { return true }
        if let gatewayStartupTask { return await gatewayStartupTask.value }

        let startupTask = Task { @MainActor [weak self] () -> Bool in
            guard let self else { return false }
            if self.gatewayProcess?.isRunning != true { self.launchGatewayProcess() }
            let startupDeadline = Date().addingTimeInterval(Self.gatewayStartupWaitSeconds)
            while Date() < startupDeadline {
                if await self.isGatewayReachable() { return true }
                if self.gatewayProcess?.isRunning == false { break } // crashed on start: see the log
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            return await self.isGatewayReachable()
        }
        gatewayStartupTask = startupTask
        let didStart = await startupTask.value
        gatewayStartupTask = nil
        print(didStart ? "🧠 Hermes gateway is up (127.0.0.1:8642)" : "⚠️ Hermes gateway did not start — see \(Self.gatewayLogFileURL.path)")
        return didStart
    }

    private func launchGatewayProcess() {
        try? FileManager.default.createDirectory(at: Self.gatewayLogFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: Self.gatewayLogFileURL.path) {
            FileManager.default.createFile(atPath: Self.gatewayLogFileURL.path, contents: nil)
        }
        let gatewayProcess = Process()
        gatewayProcess.executableURL = Self.hermesExecutableURL
        gatewayProcess.arguments = ["gateway", "run"]
        gatewayProcess.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        // Xcode injects DYLD_* paths into Troll's environment; Python must not inherit them.
        var processEnvironment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") && !$0.key.hasPrefix("__XPC_DYLD_") }
        processEnvironment["HERMES_HOME"] = Self.hermesHomeDirectoryURL.path
        // GUI apps get a minimal PATH; Hermes' tools (git, node, uv, brew) need the usual one.
        processEnvironment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        gatewayProcess.environment = processEnvironment
        if let logFileHandle = try? FileHandle(forWritingTo: Self.gatewayLogFileURL) {
            logFileHandle.seekToEndOfFile()
            gatewayProcess.standardOutput = logFileHandle
            gatewayProcess.standardError = logFileHandle
        }
        do {
            try gatewayProcess.run()
            self.gatewayProcess = gatewayProcess
            print("🧠 Started Hermes gateway (pid \(gatewayProcess.processIdentifier))")
        } catch {
            print("⚠️ Could not start Hermes gateway: \(error.localizedDescription)")
        }
    }

    /// Stops only a gateway Troll started itself; one the user started stays.
    func stopGatewayIfStartedByTroll() {
        guard let gatewayProcess, gatewayProcess.isRunning else { return }
        gatewayProcess.terminate()
        self.gatewayProcess = nil
    }

    // MARK: Running a task

    /// Sends one user request to Hermes and returns its final spoken answer.
    /// Hermes keeps the conversation history itself (keyed by the session id).
    /// Streams (SSE) so that cancelling the Swift task disconnects and Hermes
    /// interrupts the run, and so Hermes' own approval prompts (risky shell
    /// commands) can be asked aloud through `askPermission`.
    func run(
        task: String,
        situationContext: String = "",
        userSpokeIndonesian: Bool,
        reportStatus: @escaping (String) -> Void,
        askPermission: @escaping (String) async -> Bool
    ) async throws -> TaskOutcome {
        guard isInstalled else { throw HermesBrainError.notConfigured }
        guard await ensureGatewayRunning() else { throw HermesBrainError.gatewayDidNotStart }

        let replyLanguage = userSpokeIndonesian ? "Indonesian (casual, call the user \"Pak\")" : "English (call the user \"sir\")"
        let voiceInstructions = """
        You are the brain of Troll, a voice assistant on the user's Mac. Your final answer is read aloud.
        - Reply in \(replyLanguage). One to three short spoken sentences, no markdown, no lists, no URLs.
        - To see or control the Mac (apps, windows, monitors, clicking, typing, calendar, media) use the tools from the "troll" MCP server. Look with screenshot or list_ui_elements before clicking.
        - Anything the user refers to as on screen or open right now ("this document", "the first paragraph", "in Word", "what's on my screen"): take a troll screenshot FIRST and read it from the picture (or list_ui_elements / get_selected_text). Never search the disk for something that is already open.
        - No shell commands or scripts: only the troll tools and your own memory/skills/web tools.
        - Before anything irreversible (sending messages, deleting, buying, quitting apps with unsaved work) call the troll ask_permission tool and respect the answer.
        - Say what you did and the result, not how.

        \(TrollCareMind.principles(statusToolName: "the troll care_status tool"))
        """

        let requestBody: [String: Any] = [
            "model": "hermes-agent",
            "stream": true,
            "messages": [
                ["role": "system", "content": voiceInstructions],
                ["role": "user", "content": situationContext.isEmpty ? task : "\(task)\n\n\(situationContext)"]
            ]
        ]
        var completionRequest = URLRequest(url: Self.apiServerBaseURL.appendingPathComponent("chat/completions"))
        completionRequest.httpMethod = "POST"
        completionRequest.timeoutInterval = Self.taskTimeoutSeconds
        completionRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        completionRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        completionRequest.setValue("Bearer \(apiServerKey)", forHTTPHeaderField: "Authorization")
        // A task started while another Hermes task is still running gets its
        // own session: two runs on one session would collide.
        let isOnlyRunningTask = runningTaskCount == 0
        runningTaskCount += 1
        defer { runningTaskCount -= 1 }
        var taskSessionID = isOnlyRunningTask ? currentSessionID : Self.makeSessionID()
        completionRequest.setValue(taskSessionID, forHTTPHeaderField: "X-Hermes-Session-Id")
        // Whatever happens next (answer, failure, the user saying stop), the
        // model calls made so far cost money: count them in Troll's spend.
        var didRecordSpend = false
        defer {
            if !didRecordSpend {
                let unfinishedTaskSessionID = taskSessionID
                Task { @MainActor [weak self] in _ = await self?.recordSpend(ofSessionWithID: unfinishedTaskSessionID) }
            }
        }
        // Long-term memory scope: everything Troll asks lands in one "troll" channel.
        completionRequest.setValue("troll", forHTTPHeaderField: "X-Hermes-Session-Key")
        completionRequest.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        reportStatus("Hermes is thinking...")
        let (responseByteStream, urlResponse) = try await urlSession.bytes(for: completionRequest)
        let httpResponse = urlResponse as? HTTPURLResponse
        let statusCode = httpResponse?.statusCode ?? 0
        guard statusCode == 200 else {
            var errorDetail = ""
            for try await errorLine in responseByteStream.lines { errorDetail += errorLine; if errorDetail.count > 300 { break } }
            throw HermesBrainError.badResponse(statusCode: statusCode, detail: String(errorDetail.prefix(300)))
        }
        // Hermes may rotate the session id after context compression; follow it.
        if isOnlyRunningTask, let rotatedSessionID = httpResponse?.value(forHTTPHeaderField: "X-Hermes-Session-Id"), !rotatedSessionID.isEmpty {
            currentSessionID = rotatedSessionID
            taskSessionID = rotatedSessionID
        }

        var answerText = ""
        var currentEventName = ""
        for try await streamLine in responseByteStream.lines {
            try Task.checkCancellation()
            if streamLine.hasPrefix("event:") {
                currentEventName = streamLine.dropFirst("event:".count).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard streamLine.hasPrefix("data:") else { continue }
            let eventPayloadText = streamLine.dropFirst("data:".count).trimmingCharacters(in: .whitespaces)
            defer { currentEventName = "" }
            if eventPayloadText == "[DONE]" { break }
            guard let eventPayloadData = eventPayloadText.data(using: .utf8),
                  let eventPayload = try? JSONSerialization.jsonObject(with: eventPayloadData) as? [String: Any] else { continue }

            switch currentEventName {
            case "approval.request":
                await answerApprovalRequest(eventPayload, askPermission: askPermission)
            case "hermes.status", "hermes.tool.progress":
                if let statusText = Self.statusText(fromEventPayload: eventPayload) { reportStatus(statusText) }
            default:
                answerText += Self.contentDelta(fromChunk: eventPayload)
            }
        }
        let taskCostInDollars = await recordSpend(ofSessionWithID: taskSessionID)
        didRecordSpend = true
        return TaskOutcome(answerText: answerText.trimmingCharacters(in: .whitespacesAndNewlines), costInDollars: taskCostInDollars)
    }

    // MARK: Spend

    struct TaskOutcome {
        let answerText: String
        /// What this task added to the Hermes session's estimated cost (nil if Hermes could not say).
        let costInDollars: Double?
    }

    /// Estimated cost already counted per Hermes session. Hermes reports a
    /// running total per session, so each task adds only the difference.
    private var countedCostInDollarsBySessionID: [String: Double] = [:]

    /// New spend since the last count; never negative (a session total that
    /// went down — reset or rotated — must not subtract from today's spend).
    nonisolated static func uncountedCost(sessionTotalCostInDollars: Double, alreadyCountedCostInDollars: Double) -> Double {
        max(0, sessionTotalCostInDollars - alreadyCountedCostInDollars)
    }

    /// Hermes' own cost estimate for a session; when it has none, the same
    /// estimate from its token counts (input and cache writes at full price,
    /// cache reads at 10%).
    nonisolated static func sessionTotalCostInDollars(fromSessionResponse responseData: Data) -> Double? {
        guard let responseObject = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else { return nil }
        let sessionObject = responseObject["session"] as? [String: Any] ?? responseObject
        if let estimatedCost = sessionObject["estimated_cost_usd"] as? Double, estimatedCost > 0 { return estimatedCost }
        func tokenCount(_ key: String) -> Int { (sessionObject[key] as? Int) ?? 0 }
        let cacheReadTokens = tokenCount("cache_read_tokens")
        let promptTokens = tokenCount("input_tokens") + tokenCount("cache_write_tokens") + cacheReadTokens
        guard promptTokens + tokenCount("output_tokens") > 0 else { return nil }
        return TrollSpendTracker.estimatedCostInDollars(
            modelName: sessionObject["model"] as? String ?? "",
            promptTokens: promptTokens,
            cachedPromptTokens: cacheReadTokens,
            completionTokens: tokenCount("output_tokens")
        )
    }

    /// Asks Hermes what the session has cost so far and adds the part not yet
    /// counted to Troll's "Spent today". Returns that part.
    @discardableResult
    func recordSpend(ofSessionWithID sessionID: String) async -> Double? {
        var sessionRequest = URLRequest(url: Self.apiServerBaseURL.deletingLastPathComponent().appendingPathComponent("api/sessions/\(sessionID)"))
        sessionRequest.timeoutInterval = 5
        sessionRequest.setValue("Bearer \(apiServerKey)", forHTTPHeaderField: "Authorization")
        // A detached request: a cancelled task must still be able to count what it spent.
        let sessionResponse = try? await Task.detached { [urlSession] in try await urlSession.data(for: sessionRequest) }.value
        guard let (responseData, urlResponse) = sessionResponse,
              (urlResponse as? HTTPURLResponse)?.statusCode == 200,
              let sessionTotalCost = Self.sessionTotalCostInDollars(fromSessionResponse: responseData) else {
            print("⚠️ Hermes spend for session \(sessionID) could not be read — not counted")
            return nil
        }
        let newlySpent = Self.uncountedCost(
            sessionTotalCostInDollars: sessionTotalCost,
            alreadyCountedCostInDollars: countedCostInDollarsBySessionID[sessionID] ?? 0
        )
        countedCostInDollarsBySessionID[sessionID] = max(sessionTotalCost, countedCostInDollarsBySessionID[sessionID] ?? 0)
        TrollSpendTracker.addSpend(newlySpent)
        print(String(format: "💰 Hermes task ≈ $%.4f (session %@ total ≈ $%.4f)", newlySpent, sessionID, sessionTotalCost))
        return newlySpent
    }

    /// Hermes asks before risky commands; Troll asks the user aloud and posts
    /// the answer back. Only "once" or "deny" — never a standing approval.
    private func answerApprovalRequest(_ approvalEvent: [String: Any], askPermission: (String) async -> Bool) async {
        guard let runID = approvalEvent["run_id"] as? String else { return }
        // Hermes sends the flagged command plus a short reason ("recursive delete").
        let flaggedCommand = (approvalEvent["command"] as? String).map { String($0.prefix(160)) }
        let approvalReason = approvalEvent["description"] as? String
        let approvalQuestion: String
        switch (flaggedCommand, approvalReason) {
        case let (flaggedCommand?, approvalReason?): approvalQuestion = "Hermes wants to run \(flaggedCommand) (\(approvalReason)). Allow it?"
        case let (flaggedCommand?, nil): approvalQuestion = "Hermes wants to run \(flaggedCommand). Allow it?"
        case let (nil, approvalReason?): approvalQuestion = "Hermes asks: \(approvalReason.prefix(200)). Allow it?"
        case (nil, nil): approvalQuestion = "Hermes wants to do a risky step. Allow it?"
        }
        let wasApproved = await askPermission(approvalQuestion)
        var approvalBody: [String: Any] = ["choice": wasApproved ? "once" : "deny"]
        if let approvalRequestID = approvalEvent["request_id"] as? String { approvalBody["request_id"] = approvalRequestID }

        var approvalRequest = URLRequest(url: Self.apiServerBaseURL.appendingPathComponent("runs/\(runID)/approval"))
        approvalRequest.httpMethod = "POST"
        approvalRequest.timeoutInterval = 15
        approvalRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        approvalRequest.setValue("Bearer \(apiServerKey)", forHTTPHeaderField: "Authorization")
        approvalRequest.httpBody = try? JSONSerialization.data(withJSONObject: approvalBody)
        let approvalStatusCode = ((try? await urlSession.data(for: approvalRequest))?.1 as? HTTPURLResponse)?.statusCode ?? 0
        print("🧠 Hermes approval \(wasApproved ? "granted" : "denied") → HTTP \(approvalStatusCode)")
    }

    nonisolated static func contentDelta(fromChunk chunk: [String: Any]) -> String {
        guard let choices = chunk["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any] else { return "" }
        return delta["content"] as? String ?? ""
    }

    nonisolated static func statusText(fromEventPayload eventPayload: [String: Any]) -> String? {
        for candidateKey in ["message", "text", "status", "tool", "name"] {
            if let candidateText = eventPayload[candidateKey] as? String, !candidateText.isEmpty {
                return "Hermes: \(candidateText.prefix(80))"
            }
        }
        return nil
    }
}
