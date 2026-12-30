//
//  TrollSelfReviewRunner.swift
//  leanring-buddy
//
//  Runs Troll's self-review (see Memory/TrollLearning.swift) after a task:
//  one or two calls to the cheap model with the task's steps, which answers
//  with memory / skill_manage tool calls that are applied to disk.
//
//  It runs in the background after Troll has already spoken its report, so
//  it never makes the user wait, and at most one review runs at a time.
//

import Foundation

@MainActor
enum TrollSelfReviewRunner {
    /// Off switch (UserDefaults `trollSelfImprovementEnabled`); default on.
    static let isEnabledDefaultsKey = "trollSelfImprovementEnabled"
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: isEnabledDefaultsKey) as? Bool ?? true
    }

    /// Called with a short line ("new skill: video-playback-in-browser") when
    /// Troll really saved something, so the pill can show it.
    static var onLearned: ((String) -> Void)?

    private static var isReviewRunning = false

    static func reviewInBackground(transcript: TrollSelfReview.TaskTranscript, agentEndpoint: AgentEndpoint) {
        let reviewFocus = TrollSelfReview.focus(for: transcript)
        // Test harnesses turn recording off; they must not spend money or write skills.
        guard isEnabled, TrollDailyMemory.isRecordingEnabled, reviewFocus != .none, !isReviewRunning else { return }
        // Same kind of brain as the task: local stays local (free, offline),
        // cloud uses the fast, cheap model.
        let reviewEndpoint = agentEndpoint.isLocal ? agentEndpoint : TrollConfiguration.current.cloudFastEndpoint
        isReviewRunning = true
        Task { @MainActor in
            defer { isReviewRunning = false }
            // Let the spoken report start first; the review must never compete with it.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            let reviewStartDate = Date()
            let usedSkillTexts = transcript.usedSkillNames.compactMap { usedSkillName -> String? in
                guard let usedSkill = TrollSkills.skill(named: usedSkillName) else { return nil }
                return "### \(usedSkill.name) — \(usedSkill.description)\n\(usedSkill.instructions)"
            }
            let reviewClient = ChatCompletionsClient(endpoint: reviewEndpoint)
            let learnedSummaries = await TrollSelfReview.runReview(
                transcript: transcript,
                reviewFocus: reviewFocus,
                skillIndex: TrollSkills.skillIndexForContext(),
                usedSkillTexts: usedSkillTexts,
                complete: { reviewMessages, reviewTools in
                    let reviewReply = try await reviewClient.complete(messages: reviewMessages, tools: reviewTools, maximumOutputTokens: 1_500)
                    let reviewCostInDollars = reviewReply.reportedCostInDollars.flatMap { $0 > 0 ? $0 : nil }
                        ?? TrollSpendTracker.estimatedCostInDollars(
                            modelName: reviewEndpoint.modelName,
                            promptTokens: reviewReply.promptTokens,
                            cachedPromptTokens: reviewReply.cachedPromptTokens,
                            completionTokens: reviewReply.completionTokens
                        ) ?? 0
                    TrollSpendTracker.addSpend(reviewCostInDollars)
                    return TrollSelfReview.ReviewModelReply(
                        assistantMessage: TrollAgent.historySafeAssistantMessage(from: reviewReply.assistantMessage),
                        toolCalls: reviewReply.toolCalls.map {
                            TrollSelfReview.ReviewToolCall(callID: $0.callID, functionName: $0.functionName, argumentsJSON: $0.argumentsJSON)
                        }
                    )
                }
            )
            let elapsedText = String(format: "%.1f", Date().timeIntervalSince(reviewStartDate))
            if learnedSummaries.isEmpty {
                print("🧠 Self-review (\(reviewEndpoint.modelName), \(elapsedText)s): nothing to save")
            } else {
                print("🧠 Self-review (\(reviewEndpoint.modelName), \(elapsedText)s) learned: \(learnedSummaries.joined(separator: " | "))")
                onLearned?(learnedSummaries.joined(separator: ", "))
            }
        }
    }
}
