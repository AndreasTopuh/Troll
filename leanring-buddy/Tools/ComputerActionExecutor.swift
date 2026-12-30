//
//  ComputerActionExecutor.swift
//  leanring-buddy
//
//  Lets the companion actually DO things on the Mac instead of only pointing:
//  open an app, type text, and press keyboard shortcuts. The model asks for
//  these by embedding action tags in its reply:
//
//      [OPEN:TextEdit]        launch / bring an app to the front
//      [TYPE:hello world]     type text into the focused app
//      [KEY:cmd+n]            press a key or shortcut
//
//  Actions run immediately by default; a Return/Esc confirmation dialog
//  per action can be turned on (flowRequiresActionConfirmation), useful
//  because a small local model can misread a request.
//

import AppKit
import ApplicationServices
import Foundation

/// One thing the companion wants to do on the computer.
enum ComputerAction: Equatable {
    case openApplication(applicationName: String)
    case typeText(textToType: String)
    case pressKeyCombination(keyCombination: String)

    /// Human-readable description used in the confirmation dialog.
    var confirmationDescription: String {
        switch self {
        case .openApplication(let applicationName):
            return "Open the app \"\(applicationName)\""
        case .typeText(let textToType):
            let previewText = textToType.count > 200 ? String(textToType.prefix(200)) + "…" : textToType
            return "Type this text:\n\n\(previewText)"
        case .pressKeyCombination(let keyCombination):
            return "Press the keys \"\(keyCombination)\""
        }
    }
}

// MARK: - Parsing

enum ComputerActionTagParser {
    /// Hard cap so a confused model can't queue up an endless stream of actions.
    static let maximumActionsPerResponse = 10

    /// Finds every [OPEN:...], [TYPE:...] and [KEY:...] tag in the model's
    /// reply, in the order they appear. Returns the reply with those tags
    /// removed (that's what gets spoken aloud) plus the ordered action list.
    static func extractActions(from responseText: String) -> (textWithoutActionTags: String, actions: [ComputerAction]) {
        // [^\]]* lets the tag body contain anything except a closing bracket,
        // including newlines inside TYPE text.
        let actionTagPattern = #"\[(OPEN|TYPE|KEY):([^\]]*)\]"#
        guard let actionTagRegex = try? NSRegularExpression(pattern: actionTagPattern, options: [.caseInsensitive]) else {
            return (responseText, [])
        }

        let fullTextRange = NSRange(responseText.startIndex..., in: responseText)
        let tagMatches = actionTagRegex.matches(in: responseText, range: fullTextRange)

        var parsedActions: [ComputerAction] = []
        for tagMatch in tagMatches {
            guard parsedActions.count < maximumActionsPerResponse,
                  let actionTypeRange = Range(tagMatch.range(at: 1), in: responseText),
                  let actionArgumentRange = Range(tagMatch.range(at: 2), in: responseText) else {
                continue
            }
            let actionType = responseText[actionTypeRange].uppercased()
            let rawActionArgument = String(responseText[actionArgumentRange])
            // TYPE keeps its whitespace exactly (spaces/newlines are part of the
            // text to write); app names and key combos are trimmed.
            let trimmedActionArgument = rawActionArgument.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedActionArgument.isEmpty else { continue }

            switch actionType {
            case "OPEN":
                parsedActions.append(.openApplication(applicationName: trimmedActionArgument))
            case "TYPE":
                // Small models often write a line break as the two characters
                // backslash + n; turn those into real line breaks before typing.
                let textToTypeWithRealLineBreaks = rawActionArgument
                    .replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\t", with: "\t")
                parsedActions.append(.typeText(textToType: textToTypeWithRealLineBreaks))
            case "KEY":
                parsedActions.append(.pressKeyCombination(keyCombination: trimmedActionArgument.lowercased()))
            default:
                continue
            }
        }

        let textWithoutActionTags = actionTagRegex
            .stringByReplacingMatches(in: responseText, range: fullTextRange, withTemplate: "")
            .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return (textWithoutActionTags, parsedActions)
    }
}

// MARK: - Key Combination Parsing

enum KeyCombinationParser {
    /// macOS virtual key codes for a US (ANSI) keyboard layout.
    static let virtualKeyCodeByKeyName: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
        "-": 27, "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, "`": 50,
        "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53, "forwarddelete": 117,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126
    ]

    static let modifierFlagsByModifierName: [String: CGEventFlags] = [
        "cmd": .maskCommand, "command": .maskCommand,
        "shift": .maskShift,
        "opt": .maskAlternate, "option": .maskAlternate, "alt": .maskAlternate,
        "ctrl": .maskControl, "control": .maskControl
    ]

    /// Turns "cmd+shift+t" into a key code plus modifier flags.
    /// Returns nil if any part is not recognized, so we never press a wrong key.
    static func parse(_ keyCombination: String) -> (virtualKeyCode: CGKeyCode, modifierFlags: CGEventFlags)? {
        let keyCombinationParts = keyCombination
            .lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        guard let mainKeyName = keyCombinationParts.last,
              let mainVirtualKeyCode = virtualKeyCodeByKeyName[mainKeyName] else {
            return nil
        }

        var combinedModifierFlags: CGEventFlags = []
        for modifierName in keyCombinationParts.dropLast() {
            guard let modifierFlag = modifierFlagsByModifierName[modifierName] else {
                return nil
            }
            combinedModifierFlags.insert(modifierFlag)
        }
        return (mainVirtualKeyCode, combinedModifierFlags)
    }
}

// MARK: - Execution

@MainActor
final class ComputerActionExecutor {
    /// Stamped on every key/mouse event Troll posts, so the global keyboard
    /// monitor can ignore Troll's own keystrokes (an Esc typed by Troll must
    /// not cancel Troll).
    nonisolated static let syntheticEventMarker: Int64 = 0x7120_11

    nonisolated static func postSyntheticEvent(_ syntheticEvent: CGEvent) {
        syntheticEvent.setIntegerValueField(.eventSourceUserData, value: syntheticEventMarker)
        syntheticEvent.post(tap: .cghidEventTap)
    }

    /// Private event source with zero local-event suppression so synthetic cursor
    /// moves never freeze the user's physical mouse for the default 250ms interval.
    nonisolated static func makeZeroSuppressionEventSource() -> CGEventSource? {
        let eventSource = CGEventSource(stateID: .privateState)
        eventSource?.localEventsSuppressionInterval = 0
        return eventSource
    }

    /// Returns whether the user's physical pointer should be restored after an atomic
    /// synthetic mouse action at `targetLocation`.
    nonisolated static func shouldRestoreUserCursor(savedLocation: CGPoint?, targetLocation: CGPoint) -> Bool {
        guard let savedLocation else { return false }
        return hypot(savedLocation.x - targetLocation.x, savedLocation.y - targetLocation.y) > 4
    }

    /// Computes where to restore the user's physical cursor, preserving small physical
    /// mouse movements the user made during the brief synthetic action window.
    nonisolated static func restoredUserCursorLocation(
        savedUserLocation: CGPoint,
        expectedActionLocation: CGPoint,
        currentCursorLocation: CGPoint?
    ) -> CGPoint? {
        guard let currentCursorLocation else { return savedUserLocation }
        let deltaX = currentCursorLocation.x - expectedActionLocation.x
        let deltaY = currentCursorLocation.y - expectedActionLocation.y
        let drift = hypot(deltaX, deltaY)
        if drift > 120 {
            // The user intentionally flicked far away already; don't yank them back.
            return nil
        }
        return CGPoint(x: savedUserLocation.x + deltaX, y: savedUserLocation.y + deltaY)
    }

    /// Waits briefly if the user is actively holding a mouse button (e.g. dragging or selecting).
    static func waitUntilUserMouseButtonsReleased(timeoutInSeconds: TimeInterval = 2.0) async {
        let deadline = Date().addingTimeInterval(timeoutInSeconds)
        while NSEvent.pressedMouseButtons != 0, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    static func restoreUserCursorIfNeeded(
        _ savedUserLocation: CGPoint?,
        from actionLocation: CGPoint,
        using eventSource: CGEventSource?
    ) {
        guard let savedUserLocation,
              shouldRestoreUserCursor(savedLocation: savedUserLocation, targetLocation: actionLocation),
              let restoreLocation = restoredUserCursorLocation(
                savedUserLocation: savedUserLocation,
                expectedActionLocation: actionLocation,
                currentCursorLocation: CGEvent(source: nil)?.location
              ),
              let restoreMoveEvent = CGEvent(
                mouseEventSource: eventSource,
                mouseType: .mouseMoved,
                mouseCursorPosition: restoreLocation,
                mouseButton: .left
              ) else {
            return
        }
        postSyntheticEvent(restoreMoveEvent)
    }

    /// Runs a brief synthetic mouse action at `temporaryLocation` while keeping the user's
    /// physical mouse cursor unblocked and immediately restored afterwards.
    static func performPreservingUserCursor(
        at temporaryLocation: CGPoint,
        settleBeforeActionNanoseconds: UInt64 = 12_000_000,
        action: (CGEventSource?) async -> Void
    ) async {
        await waitUntilUserMouseButtonsReleased()
        guard !Task.isCancelled else { return }

        let savedUserLocation = CGEvent(source: nil)?.location
        let eventSource = makeZeroSuppressionEventSource()
        if shouldRestoreUserCursor(savedLocation: savedUserLocation, targetLocation: temporaryLocation),
           let moveEvent = CGEvent(
            mouseEventSource: eventSource,
            mouseType: .mouseMoved,
            mouseCursorPosition: temporaryLocation,
            mouseButton: .left
           ) {
            postSyntheticEvent(moveEvent)
            try? await Task.sleep(nanoseconds: settleBeforeActionNanoseconds)
        }
        await action(eventSource)
        try? await Task.sleep(nanoseconds: 12_000_000)
        restoreUserCursorIfNeeded(savedUserLocation, from: temporaryLocation, using: eventSource)
    }

    /// Executes an atomic click at `clickLocation` and immediately restores the user's
    /// physical mouse cursor so Troll appears and behaves like an independent pointer.
    static func performAtomicClick(
        at clickLocation: CGPoint,
        clickCount: Int,
        isRightClick: Bool,
        beforeButtons: (() -> Void)? = nil
    ) async {
        // Troll's own mouse first: delivered straight to the app, so the
        // user's cursor does not move at all. Only when that is not possible
        // (menus, the Dock, an older macOS) is the cursor borrowed and restored.
        if await TrollBackgroundPointer.click(at: clickLocation, clickCount: clickCount, isRightClick: isRightClick, beforeButtons: beforeButtons) {
            return
        }
        await performPreservingUserCursor(at: clickLocation, settleBeforeActionNanoseconds: 15_000_000) { eventSource in
            beforeButtons?()
            let mouseButton: CGMouseButton = isRightClick ? .right : .left
            let mouseDownType: CGEventType = isRightClick ? .rightMouseDown : .leftMouseDown
            let mouseUpType: CGEventType = isRightClick ? .rightMouseUp : .leftMouseUp
            for clickNumber in 1...max(1, clickCount) {
                for mouseEventType in [mouseDownType, mouseUpType] {
                    guard let mouseEvent = CGEvent(
                        mouseEventSource: eventSource,
                        mouseType: mouseEventType,
                        mouseCursorPosition: clickLocation,
                        mouseButton: mouseButton
                    ) else { continue }
                    // Click state tells apps this is the 2nd click of a double-click.
                    mouseEvent.setIntegerValueField(.mouseEventClickState, value: Int64(clickNumber))
                    postSyntheticEvent(mouseEvent)
                }
            }
        }
    }

    /// Executes an atomic scroll at `scrollLocation` and immediately restores the user's
    /// physical mouse cursor.
    static func performAtomicScroll(at scrollLocation: CGPoint, lines scrollLines: Int) async {
        if await TrollBackgroundPointer.scroll(at: scrollLocation, lines: scrollLines) {
            return
        }
        await performPreservingUserCursor(at: scrollLocation, settleBeforeActionNanoseconds: 12_000_000) { eventSource in
            if let scrollEvent = CGEvent(
                scrollWheelEvent2Source: eventSource,
                units: .line,
                wheelCount: 1,
                wheel1: Int32(scrollLines),
                wheel2: 0,
                wheel3: 0
            ) {
                postSyntheticEvent(scrollEvent)
            }
        }
    }

    enum ActionExecutionOutcome {
        case completedAllActions
        case stoppedByUser
        case failed(reason: String)
    }

    /// Off by default: Flow acts immediately ("open WhatsApp" just opens it).
    /// Turn the Return/Esc confirmation dialog back on with:
    ///   defaults write <bundle id> flowRequiresActionConfirmation -bool true
    static var requiresConfirmationBeforeEachAction: Bool {
        UserDefaults.standard.bool(forKey: "flowRequiresActionConfirmation")
    }

    /// Performs the actions in order (asking first only if confirmation is
    /// turned on). Stops at the first action the user declines or that fails.
    func confirmAndPerform(actions: [ComputerAction]) async -> ActionExecutionOutcome {
        guard !actions.isEmpty else { return .completedAllActions }

        // Posting synthetic key events requires Accessibility permission.
        guard AXIsProcessTrusted() else {
            return .failed(reason: "Accessibility permission is off. Turn on Troll in System Settings → Privacy & Security → Accessibility.")
        }

        for (actionIndex, action) in actions.enumerated() {
            if Self.requiresConfirmationBeforeEachAction {
                // Remember which app the user was in before our dialog takes focus,
                // so typing goes back into that app instead of into Flow.
                let applicationToRefocusAfterDialog = NSWorkspace.shared.frontmostApplication

                let userApprovedAction = askUserToConfirm(
                    action: action,
                    actionNumber: actionIndex + 1,
                    totalActionCount: actions.count
                )

                if let applicationToRefocusAfterDialog,
                   applicationToRefocusAfterDialog.bundleIdentifier != Bundle.main.bundleIdentifier {
                    applicationToRefocusAfterDialog.activate()
                    // Give the window server a moment to hand keyboard focus back.
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }

                guard userApprovedAction else {
                    print("🛑 User stopped action: \(action)")
                    return .stoppedByUser
                }
            }

            do {
                try await perform(action: action)
                print("✅ Performed action: \(action)")
            } catch {
                print("⚠️ Action failed: \(action) — \(error.localizedDescription)")
                return .failed(reason: error.localizedDescription)
            }
        }
        return .completedAllActions
    }

    /// Shows a modal dialog. Return = do it, Esc = stop.
    private func askUserToConfirm(action: ComputerAction, actionNumber: Int, totalActionCount: Int) -> Bool {
        let confirmationAlert = NSAlert()
        confirmationAlert.messageText = "Troll wants to do step \(actionNumber) of \(totalActionCount)"
        confirmationAlert.informativeText = action.confirmationDescription
        confirmationAlert.alertStyle = .informational

        let doItButton = confirmationAlert.addButton(withTitle: "Do it")
        doItButton.keyEquivalent = "\r"
        let stopButton = confirmationAlert.addButton(withTitle: "Stop")
        stopButton.keyEquivalent = "\u{1b}" // Esc

        // Troll started as a menu-bar-only app, so it must activate itself for the
        // dialog to appear in front of the user's current window.
        NSApp.activate(ignoringOtherApps: true)
        return confirmationAlert.runModal() == .alertFirstButtonReturn
    }

    private func perform(action: ComputerAction) async throws {
        switch action {
        case .openApplication(let applicationName):
            try await openApplication(named: applicationName)
        case .typeText(let textToType):
            typeTextIntoFocusedApplication(textToType)
        case .pressKeyCombination(let keyCombination):
            try pressKeyCombination(keyCombination)
        }
    }

    // MARK: Open App

    /// `waitsUntilReadyForTyping` false = return right after launch (Troll's
    /// fast "open X" command, where nothing is typed next).
    func openApplication(named applicationName: String, waitsUntilReadyForTyping: Bool = true) async throws {
        guard let applicationURL = Self.findApplicationURL(named: applicationName) else {
            throw NSError(domain: "ComputerActionExecutor", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "I couldn't find an app called \"\(applicationName)\"."])
        }

        let openConfiguration = NSWorkspace.OpenConfiguration()
        openConfiguration.activates = true
        try await NSWorkspace.shared.openApplication(at: applicationURL, configuration: openConfiguration)

        // A freshly launched app needs a moment before its window can receive
        // keystrokes; without this pause the first typed characters get lost.
        if waitsUntilReadyForTyping {
            try await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    /// Looks for "<name>.app" in the standard application folders, ignoring
    /// case, so "textedit", "TextEdit" and "Text Edit" all work.
    nonisolated static func findApplicationURL(named applicationName: String) -> URL? {
        let normalizedRequestedName = normalizeApplicationName(applicationName)
        let fileManager = FileManager.default
        let applicationSearchFolders = [
            "/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            "\(NSHomeDirectory())/Applications"
        ]

        for applicationSearchFolder in applicationSearchFolders {
            guard let folderContents = try? fileManager.contentsOfDirectory(atPath: applicationSearchFolder) else {
                continue
            }
            for folderItemName in folderContents where folderItemName.hasSuffix(".app") {
                let applicationNameWithoutExtension = String(folderItemName.dropLast(4))
                if normalizeApplicationName(applicationNameWithoutExtension) == normalizedRequestedName {
                    return URL(fileURLWithPath: applicationSearchFolder).appendingPathComponent(folderItemName)
                }
            }
        }
        return nil
    }

    nonisolated static func normalizeApplicationName(_ applicationName: String) -> String {
        applicationName
            .lowercased()
            .replacingOccurrences(of: ".app", with: "")
            .filter { !$0.isWhitespace }
    }

    // MARK: Type Text

    func typeTextIntoFocusedApplication(_ textToType: String) {
        // A keyboard event can carry a unicode string directly, which handles
        // any language and punctuation without mapping each character to a key.
        // macOS truncates long strings per event, so send small chunks.
        let utf16CharactersToType = Array(textToType.utf16)
        let maximumCharactersPerKeyEvent = 20
        var chunkStartIndex = 0

        while chunkStartIndex < utf16CharactersToType.count {
            let chunkEndIndex = min(chunkStartIndex + maximumCharactersPerKeyEvent, utf16CharactersToType.count)
            let utf16Chunk = Array(utf16CharactersToType[chunkStartIndex..<chunkEndIndex])

            for isKeyDown in [true, false] {
                guard let keyboardEvent = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: isKeyDown) else {
                    continue
                }
                keyboardEvent.keyboardSetUnicodeString(stringLength: utf16Chunk.count, unicodeString: utf16Chunk)
                Self.postSyntheticEvent(keyboardEvent)
            }

            chunkStartIndex = chunkEndIndex
            // Tiny pause so slower apps don't drop or reorder chunks.
            usleep(10_000)
        }
    }

    // MARK: Press Keys

    func pressKeyCombination(_ keyCombination: String) throws {
        guard let (virtualKeyCode, modifierFlags) = KeyCombinationParser.parse(keyCombination) else {
            throw NSError(domain: "ComputerActionExecutor", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "I don't know the key \"\(keyCombination)\"."])
        }

        for isKeyDown in [true, false] {
            guard let keyboardEvent = CGEvent(keyboardEventSource: nil, virtualKey: virtualKeyCode, keyDown: isKeyDown) else {
                continue
            }
            keyboardEvent.flags = modifierFlags
            Self.postSyntheticEvent(keyboardEvent)
        }
        usleep(150_000)
    }
}
