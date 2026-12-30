//
//  TrollLocalBrain.swift
//  leanring-buddy
//
//  Gets the local brain (Ollama on this Mac) ready before a local agent task:
//  starts Ollama when it is not running, and swaps a model name that is not
//  installed for an installed one of the same family
//  (`TrollLocalModelChoice`, unit-tested in TrollAgentChainTests).
//
//  Why (2026-12-22): the .env asked for `qwen3.5:4b-mlx`, only
//  `qwen3.5:4b-q4_K_M` was installed and Ollama was not running, so every
//  local step failed ("model not found" / connection refused) while the
//  installed model answers a tool call in ~2 s.
//

import Foundation

nonisolated enum TrollLocalBrain {
    /// How long Troll waits for Ollama to come up after starting it.
    static let secondsToWaitForOllamaToStart: TimeInterval = 15

    /// The endpoint to run with: the same one, or the same one with an
    /// installed model. Throws an error whose text says what to do.
    static func prepare(_ agentEndpoint: AgentEndpoint, ollamaBaseURL: String) async throws -> AgentEndpoint {
        guard agentEndpoint.isLocal else { return agentEndpoint }

        var installedModelNames = await fetchInstalledModelNames(ollamaBaseURL: ollamaBaseURL)
        if installedModelNames == nil {
            print("🦙 Ollama is not running — starting it")
            startOllama()
            let waitStartDate = Date()
            while installedModelNames == nil, Date().timeIntervalSince(waitStartDate) < secondsToWaitForOllamaToStart {
                try await Task.sleep(nanoseconds: 500_000_000)
                installedModelNames = await fetchInstalledModelNames(ollamaBaseURL: ollamaBaseURL)
            }
            if installedModelNames != nil {
                print("🦙 Ollama started in \(String(format: "%.1f", Date().timeIntervalSince(waitStartDate)))s")
            }
        }
        guard let installedModelNames else {
            throw NSError(domain: "OllamaAPI", code: -10, userInfo: [
                NSLocalizedDescriptionKey: "Ollama is not running and could not be started at \(ollamaBaseURL)."
            ])
        }

        guard let chosenModelName = TrollLocalModelChoice.modelToUse(
            configuredModelName: agentEndpoint.modelName,
            installedModelNames: installedModelNames
        ) else {
            throw NSError(domain: "OllamaAPI", code: 404, userInfo: [
                NSLocalizedDescriptionKey: "The local model \(agentEndpoint.modelName) is not installed (installed: \(installedModelNames.joined(separator: ", "))). Run: ollama pull \(agentEndpoint.modelName)"
            ])
        }
        if chosenModelName == agentEndpoint.modelName { return agentEndpoint }

        print("🦙 Local model \(agentEndpoint.modelName) is not installed — using \(chosenModelName) (same family). Set TROLL_LOCAL_AGENT_MODEL=\(chosenModelName) in the .env to make this permanent.")
        return AgentEndpoint(
            baseURL: agentEndpoint.baseURL,
            modelName: chosenModelName,
            apiKey: agentEndpoint.apiKey,
            maximumSteps: agentEndpoint.maximumSteps,
            taskCostLimitInDollars: agentEndpoint.taskCostLimitInDollars,
            authentication: agentEndpoint.authentication
        )
    }

    /// Model names from Ollama's /api/tags, or nil when Ollama does not answer.
    static func fetchInstalledModelNames(ollamaBaseURL: String) async -> [String]? {
        guard let tagsURL = URL(string: ollamaBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/tags") else { return nil }
        var tagsRequest = URLRequest(url: tagsURL, timeoutInterval: 2)
        tagsRequest.httpMethod = "GET"
        guard let (responseData, response) = try? await URLSession.shared.data(for: tagsRequest),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let responseObject = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let modelEntries = responseObject["models"] as? [[String: Any]] else { return nil }
        return modelEntries.compactMap { $0["name"] as? String }
    }

    /// Opens the Ollama app when it is installed (it starts the server and
    /// keeps it running); otherwise runs `ollama serve` in the background.
    private static func startOllama() {
        let ollamaApplicationURL = URL(fileURLWithPath: "/Applications/Ollama.app")
        let ollamaServerProcess = Process()
        if FileManager.default.fileExists(atPath: ollamaApplicationURL.path) {
            ollamaServerProcess.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            ollamaServerProcess.arguments = ["-g", "-a", ollamaApplicationURL.path]
        } else if let ollamaCommandPath = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            ollamaServerProcess.executableURL = URL(fileURLWithPath: ollamaCommandPath)
            ollamaServerProcess.arguments = ["serve"]
            ollamaServerProcess.standardOutput = FileHandle.nullDevice
            ollamaServerProcess.standardError = FileHandle.nullDevice
        } else {
            print("🦙 Ollama is not installed (no Ollama.app, no ollama command)")
            return
        }
        do {
            try ollamaServerProcess.run()
        } catch {
            print("🦙 Could not start Ollama: \(error.localizedDescription)")
        }
    }
}

/// Keeps Ollama's prompt cache pointing at the part every agent task shares
/// (system prompt + tools), so a new task's first step reads only its own
/// message: measured 24 s → 4.2–4.8 s (see OllamaNativeChat.swift). Runs at
/// launch / when a local mode is chosen (~21 s, in the background) and again
/// after every local task (~1.4 s). The system prompt differs by reply
/// language, so the re-warm uses the language of the task that just ran.
@MainActor
enum TrollLocalBrainWarmUp {
    private static var isWarmUpRunning = false
    /// Local agent tasks running now. A re-warm while one runs would push
    /// that task's own prompt out of Ollama's cache (its next step: ~24 s).
    private static var runningLocalTaskCount = 0

    static func localTaskStarted() { runningLocalTaskCount += 1 }

    /// Re-warms only when this was the last running local task.
    static func localTaskFinished(_ agentEndpoint: AgentEndpoint, replyInIndonesian: Bool) {
        runningLocalTaskCount = max(0, runningLocalTaskCount - 1)
        guard runningLocalTaskCount == 0 else { return }
        warmUpInBackground(agentEndpoint, replyInIndonesian: replyInIndonesian)
    }
    private static let warmUpSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    static func warmUpInBackground(_ agentEndpoint: AgentEndpoint, replyInIndonesian: Bool) {
        guard agentEndpoint.isLocal, !isWarmUpRunning else { return }
        isWarmUpRunning = true
        let ollamaBaseURL = TrollConfiguration.current.ollamaBaseURL
        Task.detached(priority: .utility) {
            let warmUpStartDate = Date()
            do {
                let readyAgentEndpoint = try await TrollLocalBrain.prepare(agentEndpoint, ollamaBaseURL: ollamaBaseURL)
                let warmUpRequestBody = OllamaNativeChat.warmUpRequestBody(
                    modelName: readyAgentEndpoint.modelName,
                    systemPrompt: TrollAgent.agentSystemPrompt(replyInIndonesian: replyInIndonesian),
                    tools: TrollAgent.toolDefinitions
                )
                let warmUpResponse = try await OllamaNativeChat.send(requestBody: warmUpRequestBody, openAIBaseURL: readyAgentEndpoint.baseURL, session: await warmUpSession)
                let promptReadSeconds = Double(warmUpResponse["prompt_eval_duration"] as? Int ?? 0) / 1_000_000_000
                print("🦙 Local agent warm (\(readyAgentEndpoint.modelName), \(replyInIndonesian ? "Indonesian" : "English") prompt, \(warmUpResponse["prompt_eval_count"] as? Int ?? 0) tokens, read in \(String(format: "%.1f", promptReadSeconds))s) in \(String(format: "%.1f", Date().timeIntervalSince(warmUpStartDate)))s")
            } catch {
                print("🦙 Local agent warm-up skipped: \(error.localizedDescription)")
            }
            await MainActor.run { isWarmUpRunning = false }
        }
    }
}
