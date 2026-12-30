//
//  TrollPersonalTools.swift
//  leanring-buddy
//
//  Personal assistant features:
//    1. Long-term facts ("remember my Demo project is in ~/code/Demo"),
//       stored in memory/facts.md and given to every agent run and Gemini.
//    2. The text the user has selected in any app ("summarize this").
//    3. Apple Shortcuts: list and run the user's shortcuts.
//    5. Spend estimate per model (used for the per-task cost limit).
//    6. Restoring file backups Troll made before editing.
//    7. Today's spend, shown in the panel.
//

import AppKit
import ApplicationServices
import Foundation

// MARK: - 1. Long-term facts

/// Facts about the user. Stored in the size-limited "user" memory
/// (TrollBoundedMemory in Memory/TrollLearning.swift); kept as a thin wrapper
/// because the realtime voice session and the agent both call it.
enum TrollLongTermFacts {
    nonisolated static let factsFileURL = TrollBoundedMemory.user.fileURL

    nonisolated static func allFacts() -> [String] {
        TrollBoundedMemory.user.entries()
    }

    nonisolated static func factsForContext() -> String? {
        TrollBoundedMemory.user.contextBlock()
    }

    nonisolated static func remember(_ newFact: String) -> String {
        TrollBoundedMemory.user.add(newFact)
    }

    /// Removes every fact containing `factFragment`.
    nonisolated static func forget(_ factFragment: String) -> String {
        TrollBoundedMemory.user.remove(entriesContaining: factFragment, requireSingleMatch: false)
    }
}

// MARK: - 2. Selected text

@MainActor
enum TrollSelectedText {
    /// The text currently selected in the frontmost app. Reads it through
    /// Accessibility first (no side effects); if the app doesn't expose it,
    /// copies with cmd+c and restores the user's clipboard.
    static func selectedText(using computerActionExecutor: ComputerActionExecutor) async -> String {
        let systemWideElement = AXUIElementCreateSystemWide()
        var focusedElementValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(systemWideElement, kAXFocusedUIElementAttribute as CFString, &focusedElementValue) == .success,
           let focusedElementValue {
            var selectedTextValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(focusedElementValue as! AXUIElement, kAXSelectedTextAttribute as CFString, &selectedTextValue) == .success,
               let accessibleSelectedText = selectedTextValue as? String,
               !accessibleSelectedText.isEmpty {
                return accessibleSelectedText
            }
        }

        let previousClipboardText = NSPasteboard.general.string(forType: .string)
        let previousChangeCount = NSPasteboard.general.changeCount
        try? computerActionExecutor.pressKeyCombination("cmd+c")
        try? await Task.sleep(nanoseconds: 300_000_000)
        let didCopySomething = NSPasteboard.general.changeCount != previousChangeCount
        let copiedText = didCopySomething ? (NSPasteboard.general.string(forType: .string) ?? "") : ""
        if didCopySomething, let previousClipboardText {
            TrollUIAutomation.setClipboardText(previousClipboardText)
        }
        return copiedText
    }
}

// MARK: - 3. Apple Shortcuts

enum TrollShortcuts {
    static func listShortcuts() async -> String {
        await TrollAgent.runShellCommand("shortcuts list | head -100", timeoutInSeconds: 20)
    }

    /// Runs one of the user's Shortcuts by exact name, optionally with text input.
    static func runShortcut(named shortcutName: String, inputText: String?) async -> String {
        let quotedShortcutName = "'" + shortcutName.replacingOccurrences(of: "'", with: "'\\''") + "'"
        var shortcutCommand = "shortcuts run \(quotedShortcutName)"
        if let inputText, !inputText.isEmpty {
            let inputFilePath = NSTemporaryDirectory() + "troll-shortcut-input-\(UUID().uuidString).txt"
            try? inputText.write(toFile: inputFilePath, atomically: true, encoding: .utf8)
            shortcutCommand += " --input-path '\(inputFilePath)'; rm -f '\(inputFilePath)'"
        }
        shortcutCommand += " --output-type public.plain-text 2>&1 | head -c 4000"
        return await TrollAgent.runShellCommand(shortcutCommand, timeoutInSeconds: 90)
    }
}

// MARK: - 5 & 7. Spend

enum TrollSpendTracker {
    /// Price per 1M tokens (input, output) in USD, from OpenRouter/Bedrock pricing
    /// (checked 2026-11-12). Cached input tokens are billed at ~10%.
    nonisolated static let pricePerMillionTokensByModel: [String: (input: Double, output: Double)] = [
        "anthropic/claude-sonnet-4.6": (3.00, 15.00),
        "anthropic/claude-sonnet-4.5": (3.00, 15.00),
        "anthropic/claude-sonnet-5.5": (2.00, 10.00),
        "anthropic/claude-sonnet-5": (2.00, 10.00),
        "anthropic/claude-haiku-5.5": (0.10, 0.50),
        "anthropic/claude-haiku-4.5": (1.00, 5.00)
    ]
    /// Gemini 3.8 Live audio (Google pricing page): $0.005/min in, $0.018/min out.
    nonisolated static let geminiAudioInputDollarsPerMinute = 0.005
    nonisolated static let geminiAudioOutputDollarsPerMinute = 0.018

    nonisolated private static func resolvedPricePerMillionTokens(for modelName: String) -> (input: Double, output: Double)? {
        if let exact = pricePerMillionTokensByModel[modelName] {
            return exact
        }
        let lower = modelName.lowercased()
        if lower.contains("claude-sonnet-4-6") || lower.contains("claude-sonnet-4.6") {
            return (3.00, 15.00)
        }
        if lower.contains("claude-sonnet-4-5") || lower.contains("claude-sonnet-4.5") {
            return (3.00, 15.00)
        }
        if lower.contains("claude-haiku-4-5") || lower.contains("claude-haiku-4.5") {
            return (1.00, 5.00)
        }
        return nil
    }

    /// Estimate for one request when the provider doesn't report a cost.
    nonisolated static func estimatedCostInDollars(modelName: String, promptTokens: Int, cachedPromptTokens: Int, completionTokens: Int) -> Double? {
        guard let modelPrice = resolvedPricePerMillionTokens(for: modelName) else { return nil }
        let uncachedPromptTokens = max(promptTokens - cachedPromptTokens, 0)
        let inputCost = (Double(uncachedPromptTokens) + Double(cachedPromptTokens) * 0.1) * modelPrice.input / 1_000_000
        return inputCost + Double(completionTokens) * modelPrice.output / 1_000_000
    }

    private nonisolated static func todayKey(now: Date = Date()) -> String {
        "trollSpend-" + TrollDailyMemory.dayFileName(for: now).dropLast(3)
    }

    nonisolated static func addSpend(_ dollars: Double) {
        guard dollars > 0 else { return }
        let spendKey = todayKey()
        UserDefaults.standard.set(UserDefaults.standard.double(forKey: spendKey) + dollars, forKey: spendKey)
    }

    nonisolated static func todaysSpendInDollars() -> Double {
        UserDefaults.standard.double(forKey: todayKey())
    }
}

// MARK: - 6. Restore backups

enum TrollBackups {
    nonisolated static let backupDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Troll/backups")

    /// Backups (newest first) whose original file name contains `nameFragment`.
    nonisolated static func backups(matching nameFragment: String) -> [String] {
        let backupFileNames = (try? FileManager.default.contentsOfDirectory(atPath: backupDirectoryURL.path)) ?? []
        return backupFileNames
            .filter { nameFragment.isEmpty || $0.localizedCaseInsensitiveContains(nameFragment) }
            .sorted(by: >)
    }

    /// Puts a backup back in place. The current version is backed up first,
    /// so restoring can itself be undone.
    nonisolated static func restore(backupFileName: String, toPath targetPath: String) -> String {
        let backupFileURL = backupDirectoryURL.appendingPathComponent(backupFileName)
        guard FileManager.default.fileExists(atPath: backupFileURL.path) else {
            return "Error: no backup named \(backupFileName). Use list_backups."
        }
        let targetFileURL = TrollAgent.fileURL(fromPath: targetPath)
        do {
            try TrollAgent.backUpFileIfItExists(targetFileURL)
            if FileManager.default.fileExists(atPath: targetFileURL.path) {
                try FileManager.default.removeItem(at: targetFileURL)
            }
            try FileManager.default.copyItem(at: backupFileURL, to: targetFileURL)
            return "Restored \(targetFileURL.path) from \(backupFileName) (the version before restoring was backed up too)."
        } catch {
            return "Error: \(error.localizedDescription)"
        }
    }
}
