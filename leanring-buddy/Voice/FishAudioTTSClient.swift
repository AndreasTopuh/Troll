//
//  FishAudioTTSClient.swift
//  leanring-buddy
//
//  Fish Audio cloud text-to-speech (https://fish.audio): natural Indonesian
//  and English voices. Settings and API keys are read at runtime from
//
//      ~/Library/Application Support/Troll/.env
//
//  so no secret is compiled into the app. Expected keys:
//      FISH_API_KEY, FISH_API_KEY2, FISH_API_KEY3, ...   (tried in order)
//      FISH_MODEL            e.g. s2.1-pro-free
//      FISH_TEMPERATURE      e.g. 0.8
//      FISH_VOICE_ID_ID      voice for Indonesian replies
//      FISH_VOICE_ID_EN      voice for English and everything else
//
//  Note: the text being spoken is sent to Fish Audio's servers.
//

import Foundation

@MainActor
final class FishAudioTTSClient {
    struct Configuration {
        let apiKeys: [String]
        let modelName: String
        let temperature: Double
        let indonesianVoiceID: String?
        let englishVoiceID: String?
    }

    static let environmentFileURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Troll/.env")

    private let configuration: Configuration
    private let textToSpeechEndpointURL = URL(string: "https://api.fish.audio/v1/tts")!
    private let session: URLSession

    /// Index of the API key that last worked, so we don't retry dead keys
    /// (out of credits / revoked) on every sentence.
    private var currentAPIKeyIndex = 0

    /// Returns nil when the .env file or its API keys are missing, in which
    /// case Flow simply uses the next voice engine.
    init?() {
        guard let loadedConfiguration = Self.loadConfiguration(from: Self.environmentFileURL) else {
            return nil
        }
        self.configuration = loadedConfiguration

        let sessionConfiguration = URLSessionConfiguration.default
        sessionConfiguration.timeoutIntervalForRequest = 20
        sessionConfiguration.timeoutIntervalForResource = 40
        sessionConfiguration.urlCache = nil
        self.session = URLSession(configuration: sessionConfiguration)

        print("🐟 Fish Audio ready: \(loadedConfiguration.apiKeys.count) key(s), model \(loadedConfiguration.modelName)")
    }

    /// Returns MP3 audio for `text`. Tries each API key in turn when one is
    /// rejected (invalid, out of credits, or rate limited).
    func synthesizeSpeech(for text: String, languageCode: String?) async throws -> Data {
        let voiceIDForLanguage = languageCode == "id"
            ? (configuration.indonesianVoiceID ?? configuration.englishVoiceID)
            : (configuration.englishVoiceID ?? configuration.indonesianVoiceID)

        var requestBody: [String: Any] = [
            "text": text,
            "format": "mp3",
            "temperature": configuration.temperature,
            "normalize": true,
            "latency": "normal"
        ]
        if let voiceIDForLanguage {
            requestBody["reference_id"] = voiceIDForLanguage
        }
        let requestBodyData = try JSONSerialization.data(withJSONObject: requestBody)

        var lastFailureDescription = "no API key tried"
        for attemptNumber in 0..<configuration.apiKeys.count {
            try Task.checkCancellation()
            let apiKeyIndex = (currentAPIKeyIndex + attemptNumber) % configuration.apiKeys.count

            var request = URLRequest(url: textToSpeechEndpointURL)
            request.httpMethod = "POST"
            request.setValue("Bearer \(configuration.apiKeys[apiKeyIndex])", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(configuration.modelName, forHTTPHeaderField: "model")
            request.httpBody = requestBodyData

            let (responseData, response) = try await session.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1

            if (200...299).contains(statusCode) {
                currentAPIKeyIndex = apiKeyIndex
                return responseData
            }

            // Never log the key itself — only which slot failed.
            let errorBodyPreview = String(data: responseData.prefix(200), encoding: .utf8) ?? ""
            lastFailureDescription = "key slot \(apiKeyIndex + 1) → HTTP \(statusCode): \(errorBodyPreview)"
            print("⚠️ Fish Audio \(lastFailureDescription)")

            let isKeySpecificFailure = [401, 402, 403, 429].contains(statusCode)
            guard isKeySpecificFailure else { break }
        }

        throw NSError(domain: "FishAudioTTS", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Fish Audio failed (\(lastFailureDescription))"])
    }

    // MARK: - .env Parsing

    nonisolated static func loadConfiguration(from environmentFileURL: URL) -> Configuration? {
        guard let environmentFileText = try? String(contentsOf: environmentFileURL, encoding: .utf8) else {
            return nil
        }
        let environmentValues = parseEnvironmentFile(environmentFileText)

        // FISH_API_KEY, then FISH_API_KEY2, FISH_API_KEY3, ... in order.
        var apiKeys: [String] = []
        if let firstAPIKey = environmentValues["FISH_API_KEY"], !firstAPIKey.isEmpty {
            apiKeys.append(firstAPIKey)
        }
        for apiKeySlotNumber in 2...20 {
            if let additionalAPIKey = environmentValues["FISH_API_KEY\(apiKeySlotNumber)"], !additionalAPIKey.isEmpty {
                apiKeys.append(additionalAPIKey)
            }
        }
        guard !apiKeys.isEmpty else { return nil }

        return Configuration(
            apiKeys: apiKeys,
            modelName: environmentValues["FISH_MODEL"].flatMap { $0.isEmpty ? nil : $0 } ?? "s2.1-pro-free",
            temperature: environmentValues["FISH_TEMPERATURE"].flatMap(Double.init) ?? 0.7,
            indonesianVoiceID: environmentValues["FISH_VOICE_ID_ID"].flatMap { $0.isEmpty ? nil : $0 },
            englishVoiceID: environmentValues["FISH_VOICE_ID_EN"].flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    /// Minimal KEY=VALUE parser: skips blank lines and # comments, strips
    /// optional surrounding quotes and an optional leading `export `.
    nonisolated static func parseEnvironmentFile(_ environmentFileText: String) -> [String: String] {
        var parsedValues: [String: String] = [:]
        for rawLine in environmentFileText.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("export ") {
                line = String(line.dropFirst("export ".count))
            }
            guard let equalsSignIndex = line.firstIndex(of: "=") else { continue }

            let key = line[..<equalsSignIndex].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: equalsSignIndex)...].trimmingCharacters(in: .whitespaces)
            let isWrappedInQuotes = value.count >= 2
                && ((value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")))
            if isWrappedInQuotes {
                value = String(value.dropFirst().dropLast())
            }
            parsedValues[key] = value
        }
        return parsedValues
    }
}
