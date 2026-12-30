//
//  TrollConfiguration.swift
//  leanring-buddy
//
//  Which AI models Troll uses, read from ~/Library/Application Support/Troll/.env
//  at launch. The panel's Cloud / Local switch picks which brain answers;
//  the models behind each are set here (edit .env, then restart Troll).
//
//  CLOUD brain (default OpenRouter, or direct Amazon Bedrock):
//      OpenRouter (default when PROVIDER=openrouter or omitted):
//          TROLL_CLOUD_BASE_URL=https://openrouter.ai/api/v1      (default)
//          TROLL_CLOUD_MODEL=anthropic/claude-sonnet-4.6          (default, or MODEL) multi-step computer work
//          TROLL_CLOUD_FAST_MODEL=anthropic/claude-haiku-4.5      (default, or MODEL_FAST) conversation + simple actions
//          TROLL_CLOUD_API_KEY=...        (optional; otherwise OPENROUTER_API_KEY)
//          TROLL_CLOUD_PROVIDERS=amazon-bedrock    (default, or PAPIN_OR_PROVIDER; comma-separated OpenRouter slugs)
//          TROLL_CLOUD_PROVIDER_FALLBACKS=false    (default false when pinning Amazon Bedrock; set true to allow fallbacks)
//          Always sent: provider.data_collection = "deny" (no providers that train on prompts).
//
//      Direct Amazon Bedrock (no OpenRouter middleman; set PROVIDER=bedrock or PROVIDER=amazon):
//          PROVIDER=bedrock               (also accepts: amazon, aws, aws-bedrock, amazon-bedrock)
//          AWS_REGION=us-east-1           (default us-east-1; or AWS_DEFAULT_REGION / BEDROCK_REGION)
//          Auth (either one):
//            AWS_BEARER_TOKEN_BEDROCK=...                     (Bedrock API key)
//            or AWS_ACCESS_KEY_ID=... + AWS_SECRET_ACCESS_KEY=... (+ optional AWS_SESSION_TOKEN)
//          Models (auto-maps MODEL/MODEL_FAST Claude slugs -> global inference profiles unless set):
//            TROLL_BEDROCK_MODEL=global.anthropic.claude-sonnet-4-6
//            TROLL_BEDROCK_FAST_MODEL=global.anthropic.claude-haiku-4-5-20251001-v1:0
//            BEDROCK_INFERENCE_PROFILE_PREFIX=global          (optional: global, us, eu, apac)
//
//  LOCAL brain — free and private, runs in Ollama on this Mac:
//      TROLL_QUICK_MODEL=qwen3.5:4b-mlx        (default, or TROLL_AGENT_MODEL) answers + simple actions
//      TROLL_LOCAL_AGENT_MODEL=qwen3.5:4b-mlx  (default, or TROLL_AGENT_MODEL) multi-step work; needs tools + vision
//      TROLL_OLLAMA_URL=http://127.0.0.1:11434
//
//  REALTIME voice (Gemini Live: gemini-3.8-live, falling back to
//  gemini-2.5-flash-native-audio-latest) — instant conversation; computer work
//  is handed to the CLOUD model. Keys tried in order: GEMINI_API_KEY, GEMINI_API_KEY_BACKUP
//
//  Both: TROLL_AGENT_MAX_STEPS=25, TROLL_TASK_COST_LIMIT=0.20 (USD; asks before going over)
//

import Foundation

nonisolated enum CloudAuthentication: Equatable, Sendable {
    case none
    case bearerToken(String)
    case awsBedrockBearer(token: String, region: String)
    case awsBedrockSigV4(accessKeyID: String, secretAccessKey: String, sessionToken: String?, region: String)
}

/// One OpenAI-compatible or direct Amazon Bedrock model endpoint the agent can talk to.
nonisolated struct AgentEndpoint: Sendable {
    let baseURL: String
    let modelName: String
    let apiKey: String?
    let maximumSteps: Int
    /// The agent asks before spending more than this on one task.
    var taskCostLimitInDollars: Double = 0.20
    var authentication: CloudAuthentication = .none

    var isLocal: Bool {
        baseURL.contains("127.0.0.1") || baseURL.contains("localhost")
    }

    var effectiveAuthentication: CloudAuthentication {
        if authentication != .none {
            return authentication
        }
        if let apiKey, !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .bearerToken(apiKey)
        }
        return .none
    }

    var isBedrock: Bool {
        switch effectiveAuthentication {
        case .awsBedrockBearer, .awsBedrockSigV4:
            return true
        case .none, .bearerToken:
            return baseURL.lowercased().contains("amazonaws.com")
        }
    }

    var hasCloudCredentials: Bool {
        effectiveAuthentication != .none
    }
}

enum TrollBrainMode: String {
    case realtime
    case realtimeLocal
    case cloud
    case local

    nonisolated var usesRealtimeVoice: Bool {
        self == .realtime || self == .realtimeLocal
    }

    nonisolated var usesLocalToolAgent: Bool {
        self == .local || self == .realtimeLocal
    }
}

struct TrollConfiguration {
    let quickModelName: String
    let ollamaBaseURL: String
    let cloudAgentEndpoint: AgentEndpoint
    /// Fast, cheap cloud model for conversation and one-step actions.
    let cloudFastEndpoint: AgentEndpoint
    let localAgentEndpoint: AgentEndpoint
    /// Gemini Live keys: main first, then backups (rotated when one is rejected).
    let geminiAPIKeys: [String]

    static let environmentFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Troll/.env")

    /// Loaded once at launch from the .env file.
    static let current: TrollConfiguration = {
        let environmentFileText = (try? String(contentsOf: environmentFileURL, encoding: .utf8)) ?? ""
        let configuration = TrollConfiguration.make(
            from: FishAudioTTSClient.parseEnvironmentFile(environmentFileText)
        )
        let providerSummary: String
        switch configuration.cloudAgentEndpoint.effectiveAuthentication {
        case .awsBedrockSigV4(_, _, _, let region):
            providerSummary = "Amazon Bedrock (SigV4 \(region))"
        case .awsBedrockBearer(_, let region):
            providerSummary = "Amazon Bedrock (Bearer \(region))"
        case .bearerToken:
            providerSummary = configuration.cloudAgentEndpoint.baseURL.contains("openrouter.ai") ? "OpenRouter" : "Custom Cloud"
        case .none:
            providerSummary = configuration.cloudAgentEndpoint.isBedrock ? "Amazon Bedrock (NO AWS CREDENTIALS)" : "OpenRouter (NO API KEY)"
        }
        print("⚙️ Troll config — provider: \(providerSummary) | cloud fast: \(configuration.cloudFastEndpoint.modelName) | cloud heavy: \(configuration.cloudAgentEndpoint.modelName) | local quick: \(configuration.quickModelName) | local agent: \(configuration.localAgentEndpoint.modelName) | realtime keys: \(configuration.geminiAPIKeys.count)")
        return configuration
    }()

    nonisolated static func resolveBedrockModelID(
        configured: String?,
        isFast: Bool,
        profilePrefix: String = "global"
    ) -> String {
        let trimmedPrefix = profilePrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectivePrefix = trimmedPrefix.isEmpty ? "global" : trimmedPrefix
        let fallbackID = isFast
            ? "\(effectivePrefix).anthropic.claude-haiku-4-5-20251001-v1:0"
            : "\(effectivePrefix).anthropic.claude-sonnet-4-6"

        guard var raw = configured?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return fallbackID
        }
        if raw.hasPrefix("bedrock/") {
            raw = String(raw.dropFirst("bedrock/".count))
        }
        let bedrockPrefixes = [
            "anthropic.", "global.", "us.", "eu.", "apac.", "jp.", "au.",
            "arn:", "amazon.", "meta.", "mistral.", "cohere.", "deepseek.", "qwen."
        ]
        if bedrockPrefixes.contains(where: { raw.hasPrefix($0) }) {
            return raw
        }

        let normalized = raw.lowercased()
        if normalized == "anthropic/claude-sonnet-4.6" || normalized == "claude-sonnet-4.6" || normalized == "claude-sonnet-4-6" {
            return "\(effectivePrefix).anthropic.claude-sonnet-4-6"
        }
        if normalized == "anthropic/claude-haiku-4.5" || normalized == "claude-haiku-4.5" || normalized == "claude-haiku-4-5"
            || normalized == "anthropic/claude-haiku-4-5-20251001" {
            return "\(effectivePrefix).anthropic.claude-haiku-4-5-20251001-v1:0"
        }
        if normalized == "anthropic/claude-sonnet-4.5" || normalized == "claude-sonnet-4.5" || normalized == "claude-sonnet-4-5" {
            return "\(effectivePrefix).anthropic.claude-sonnet-4-5-20250929-v1:0"
        }
        if normalized.hasPrefix("anthropic/") {
            let modelSuffix = String(raw.dropFirst("anthropic/".count)).replacingOccurrences(of: ".", with: "-")
            return "\(effectivePrefix).anthropic.\(modelSuffix)"
        }
        return raw
    }

    nonisolated static func make(from environmentValues: [String: String]) -> TrollConfiguration {
        func value(_ key: String) -> String? {
            guard let rawValue = environmentValues[key]?.trimmingCharacters(in: .whitespaces), !rawValue.isEmpty else {
                return nil
            }
            return rawValue
        }

        let ollamaBaseURL = value("TROLL_OLLAMA_URL") ?? "http://127.0.0.1:11434"
        let defaultLocalModel = value("TROLL_AGENT_MODEL") ?? "qwen3.5:4b-mlx"
        let quickModelName = value("TROLL_QUICK_MODEL") ?? defaultLocalModel
        let maximumSteps = value("TROLL_AGENT_MAX_STEPS").flatMap(Int.init) ?? 25
        let taskCostLimitInDollars = value("TROLL_TASK_COST_LIMIT").flatMap(Double.init) ?? 0.20

        let providerName = (value("TROLL_CLOUD_PROVIDER") ?? value("PROVIDER") ?? "").lowercased()
        let directBedrockProviders: Set<String> = [
            "bedrock", "aws", "aws-bedrock", "amazon", "amazon-bedrock", "bedrock-runtime"
        ]
        let explicitCloudBaseURL = value("TROLL_CLOUD_BASE_URL")
        let awsBearerToken = value("AWS_BEARER_TOKEN_BEDROCK") ?? value("BEDROCK_API_KEY")
        let awsAccessKeyID = value("AWS_ACCESS_KEY_ID")
        let awsSecretAccessKey = value("AWS_SECRET_ACCESS_KEY")
        let awsSessionToken = value("AWS_SESSION_TOKEN")
        let hasAWSCredentials = awsBearerToken != nil || (awsAccessKeyID != nil && awsSecretAccessKey != nil)

        let explicitTrollProvider = value("TROLL_CLOUD_PROVIDER")?.lowercased()
        let usesDirectBedrock = directBedrockProviders.contains(providerName)
            || (explicitCloudBaseURL?.lowercased().contains("amazonaws.com") == true)
            || (hasAWSCredentials && explicitTrollProvider != "openrouter")

        if usesDirectBedrock {
            let awsRegion = value("AWS_REGION") ?? value("AWS_DEFAULT_REGION") ?? value("BEDROCK_REGION") ?? "us-east-1"
            let bedrockBaseURL = (
                value("AWS_ENDPOINT_URL_BEDROCK_RUNTIME")
                ?? (explicitCloudBaseURL?.lowercased().contains("amazonaws.com") == true ? explicitCloudBaseURL : nil)
                ?? "https://bedrock-runtime.\(awsRegion).amazonaws.com"
            ).trimmingCharacters(in: CharacterSet(charactersIn: "/"))

            let auth: CloudAuthentication
            if let awsBearerToken {
                auth = .awsBedrockBearer(token: awsBearerToken, region: awsRegion)
            } else if let awsAccessKeyID, let awsSecretAccessKey {
                auth = .awsBedrockSigV4(
                    accessKeyID: awsAccessKeyID,
                    secretAccessKey: awsSecretAccessKey,
                    sessionToken: awsSessionToken,
                    region: awsRegion
                )
            } else {
                auth = .none
            }

            let profilePrefix = value("BEDROCK_INFERENCE_PROFILE_PREFIX")
                ?? value("TROLL_BEDROCK_PROFILE_PREFIX")
                ?? "global"
            let heavyModelID = resolveBedrockModelID(
                configured: value("TROLL_BEDROCK_MODEL") ?? value("BEDROCK_MODEL") ?? value("TROLL_CLOUD_MODEL") ?? value("MODEL"),
                isFast: false,
                profilePrefix: profilePrefix
            )
            let fastModelID = resolveBedrockModelID(
                configured: value("TROLL_BEDROCK_FAST_MODEL") ?? value("BEDROCK_MODEL_FAST") ?? value("TROLL_CLOUD_FAST_MODEL") ?? value("MODEL_FAST"),
                isFast: true,
                profilePrefix: profilePrefix
            )

            return TrollConfiguration(
                quickModelName: quickModelName,
                ollamaBaseURL: ollamaBaseURL,
                cloudAgentEndpoint: AgentEndpoint(
                    baseURL: bedrockBaseURL,
                    modelName: heavyModelID,
                    apiKey: nil,
                    maximumSteps: maximumSteps,
                    taskCostLimitInDollars: taskCostLimitInDollars,
                    authentication: auth
                ),
                cloudFastEndpoint: AgentEndpoint(
                    baseURL: bedrockBaseURL,
                    modelName: fastModelID,
                    apiKey: nil,
                    maximumSteps: maximumSteps,
                    taskCostLimitInDollars: taskCostLimitInDollars,
                    authentication: auth
                ),
                localAgentEndpoint: AgentEndpoint(
                    baseURL: "\(ollamaBaseURL)/v1",
                    modelName: value("TROLL_LOCAL_AGENT_MODEL") ?? defaultLocalModel,
                    apiKey: nil,
                    maximumSteps: maximumSteps,
                    taskCostLimitInDollars: taskCostLimitInDollars
                ),
                // Main + backup only (user's choice, 2026-11-13).
                geminiAPIKeys: ["GEMINI_API_KEY", "GEMINI_API_KEY_BACKUP"].compactMap { value($0) }
            )
        }

        let cloudBaseURL = (explicitCloudBaseURL ?? "https://openrouter.ai/api/v1")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cloudAPIKey = value("TROLL_CLOUD_API_KEY")
            ?? (cloudBaseURL.contains("openrouter.ai") ? value("OPENROUTER_API_KEY") : nil)
        let openRouterAuth: CloudAuthentication = cloudAPIKey.map { .bearerToken($0) } ?? .none

        return TrollConfiguration(
            quickModelName: quickModelName,
            ollamaBaseURL: ollamaBaseURL,
            cloudAgentEndpoint: AgentEndpoint(
                baseURL: cloudBaseURL,
                modelName: value("TROLL_CLOUD_MODEL") ?? value("MODEL") ?? "anthropic/claude-sonnet-4.6",
                apiKey: cloudAPIKey,
                maximumSteps: maximumSteps,
                taskCostLimitInDollars: taskCostLimitInDollars,
                authentication: openRouterAuth
            ),
            cloudFastEndpoint: AgentEndpoint(
                baseURL: cloudBaseURL,
                modelName: value("TROLL_CLOUD_FAST_MODEL") ?? value("MODEL_FAST") ?? "anthropic/claude-haiku-4.5",
                apiKey: cloudAPIKey,
                maximumSteps: maximumSteps,
                taskCostLimitInDollars: taskCostLimitInDollars,
                authentication: openRouterAuth
            ),
            localAgentEndpoint: AgentEndpoint(
                baseURL: "\(ollamaBaseURL)/v1",
                modelName: value("TROLL_LOCAL_AGENT_MODEL") ?? defaultLocalModel,
                apiKey: nil,
                maximumSteps: maximumSteps,
                taskCostLimitInDollars: taskCostLimitInDollars
            ),
            // Main + backup only (user's choice, 2026-11-13).
            geminiAPIKeys: ["GEMINI_API_KEY", "GEMINI_API_KEY_BACKUP"].compactMap { value($0) }
        )
    }
}
