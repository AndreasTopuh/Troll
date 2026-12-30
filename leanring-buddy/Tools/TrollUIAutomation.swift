//
//  TrollUIAutomation.swift
//  leanring-buddy
//
//  Extra hands for the agent, built on the macOS Accessibility API and
//  AppKit so they are fast and precise instead of guessing pixels from a
//  screenshot:
//    - list_ui_elements / click_ui_element / set_text_field: find buttons,
//      fields and links by their label and press or fill them directly.
//    - click_menu_item: "File > New Window" through the app's menu bar.
//    - paste_text, get/set clipboard, drag, open_url, find_files,
//      set_volume, quit_app.
//

import AppKit
import ApplicationServices
import Foundation

@MainActor
enum TrollUIAutomation {
    /// One listed element: what the model saw, and the exact Accessibility object it saw.
    struct UIElementEntry {
        let description: TrollUIElementDescription
        let element: AXUIElement

        var elementNumber: Int { description.number }
        var role: String { description.role }
        var label: String { description.label }
    }

    /// A saved list_ui_elements result (NOCA's "look"): its numbers point at these exact elements.
    struct UIElementListing {
        let applicationName: String
        let processIdentifier: pid_t
        let windowTitle: String?
        let entries: [UIElementEntry]
        let listableCount: Int
        let query: String?
        let end: TrollUIElementWalkEnd
        let skippedDeeperParts: Bool

        var descriptions: [TrollUIElementDescription] { entries.map(\.description) }

        var text: String {
            TrollUIElementListText.text(
                applicationName: applicationName,
                windowTitle: windowTitle,
                shown: descriptions,
                listableCount: listableCount,
                query: query,
                end: end,
                skippedDeeperParts: skippedDeeperParts
            )
        }

        func entry(numbered number: Int) -> UIElementEntry? {
            entries.first { $0.elementNumber == number }
        }
    }

    enum UIAutomationError: LocalizedError {
        case applicationNotRunning(String)
        case noOpenWindow(String)
        case nothingMatched(String)
        case actionRefused(String)

        var errorDescription: String? {
            switch self {
            case .applicationNotRunning(let applicationName): return "\(applicationName) is not running."
            case .noOpenWindow(let applicationName): return "\(applicationName) has no open window to read. Open one first (open_app brings its window back), or take a screenshot."
            case .nothingMatched(let description): return "Nothing matched \(description). Call list_ui_elements to see what is there."
            case .actionRefused(let detail): return "macOS refused the action (\(detail))."
            }
        }
    }

    /// Roles worth showing the model: things you can press, type into, or read.
    private static let interestingRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXLink", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXTab", "AXSearchField", "AXCell",
        "AXStaticText", "AXImage", "AXMenuItem", "AXSlider", "AXDisclosureTriangle"
    ]
    /// The longest a single Accessibility call may wait for a busy app (the macOS default is 6 s).
    private static let secondsPerAccessibilityCall: Float = 0.5

    // MARK: Applications

    static func runningApplication(named applicationName: String?) -> NSRunningApplication? {
        guard let applicationName, !applicationName.isEmpty else {
            return NSWorkspace.shared.frontmostApplication
        }
        let normalizedRequestedName = ComputerActionExecutor.normalizeApplicationName(applicationName)
        return NSWorkspace.shared.runningApplications.first { runningApplication in
            guard runningApplication.activationPolicy == .regular,
                  let localizedName = runningApplication.localizedName else { return false }
            let normalizedRunningName = ComputerActionExecutor.normalizeApplicationName(localizedName)
            return normalizedRunningName == normalizedRequestedName
                || normalizedRunningName.contains(normalizedRequestedName)
                || normalizedRequestedName.contains(normalizedRunningName)
        }
    }

    /// Electron/Chromium apps (WhatsApp, VS Code, Antigravity, Chrome…) only
    /// expose their full accessibility tree after being asked to.
    private static func enableFullAccessibilityTree(for applicationElement: AXUIElement) {
        AXUIElementSetAttributeValue(applicationElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(applicationElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    // MARK: Reading attributes

    private static func attribute<ValueType>(_ attributeName: String, of element: AXUIElement, as _: ValueType.Type) -> ValueType? {
        var attributeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attributeName as CFString, &attributeValue) == .success else { return nil }
        return attributeValue as? ValueType
    }

    private static func frame(of element: AXUIElement) -> CGRect {
        var position = CGPoint.zero
        var size = CGSize.zero
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
           let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID() {
            AXValueGetValue(positionValue as! AXValue, .cgPoint, &position)
        }
        if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
           let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID() {
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: position, size: size)
    }

    /// The most human-readable name of an element (title, description, placeholder, value).
    private static func label(of element: AXUIElement) -> String {
        let candidateLabels = [
            attribute(kAXTitleAttribute as String, of: element, as: String.self),
            attribute(kAXDescriptionAttribute as String, of: element, as: String.self),
            attribute(kAXPlaceholderValueAttribute as String, of: element, as: String.self),
            attribute(kAXHelpAttribute as String, of: element, as: String.self),
            attribute(kAXValueAttribute as String, of: element, as: String.self)
        ]
        let firstLabel = candidateLabels.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
        return String(firstLabel.replacingOccurrences(of: "\n", with: " ").prefix(80))
    }

    // MARK: list_ui_elements

    /// Several attributes in ONE Accessibility call (each call is a round trip to the app).
    /// Attributes the element does not have come back as nil.
    private static func attributeValues(_ attributeNames: [String], of element: AXUIElement) -> [CFTypeRef?] {
        var valuesArray: CFArray?
        let copyResult = AXUIElementCopyMultipleAttributeValues(element, attributeNames as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesArray)
        guard copyResult == .success, let values = valuesArray as [AnyObject]?, values.count == attributeNames.count else {
            return Array(repeating: nil, count: attributeNames.count)
        }
        return values.map { value in
            // A missing attribute is reported as an AXValue holding an error.
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { return nil }
            return value as CFTypeRef
        }
    }

    private static func pointValue(_ value: CFTypeRef?) -> CGPoint? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    private static func sizeValue(_ value: CFTypeRef?) -> CGSize? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    private static let describedAttributeNames: [String] = [
        kAXTitleAttribute as String, kAXDescriptionAttribute as String, kAXPlaceholderValueAttribute as String,
        kAXHelpAttribute as String, kAXValueAttribute as String, kAXPositionAttribute as String,
        kAXSizeAttribute as String, kAXEnabledAttribute as String, kAXFocusedAttribute as String,
        kAXSelectedAttribute as String, kAXExpandedAttribute as String, kAXSubroleAttribute as String, "AXProtected"
    ]

    /// How a listing shows an element of `role` (with "AX"), or nil when it does not belong in the list.
    /// `number` is filled in by the walk.
    private static func describedElement(_ element: AXUIElement, role: String) -> (description: TrollUIElementDescription, frame: CGRect)? {
        guard interestingRoles.contains(role) else { return nil }
        let values = attributeValues(describedAttributeNames, of: element)
        let title = values[0] as? String, accessibilityDescription = values[1] as? String
        let placeholder = values[2] as? String, help = values[3] as? String
        let rawValue = values[4]
        let elementFrame = CGRect(origin: pointValue(values[5]) ?? .zero, size: sizeValue(values[6]) ?? .zero)
        guard elementFrame.width > 1 && elementFrame.height > 1 else { return nil }

        let isProtected = TrollUIElementNaming.isProtected(role: role, subrole: values[11] as? String, protectedAttribute: (values[12] as? NSNumber)?.boolValue)
        let valueText = rawValue as? String
        let elementLabel = TrollUIElementNaming.label(role: role, title: title, description: accessibilityDescription, placeholder: placeholder, help: help, value: valueText, isProtected: isProtected)
        let isTextEntry = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(role)
        guard !elementLabel.isEmpty || isTextEntry else { return nil }

        let isToggle = role == "AXCheckBox" || role == "AXRadioButton"
        var shownValue = TrollUIElementNaming.shownValue(role: role, value: valueText, label: elementLabel, isProtected: isProtected)
        if shownValue == nil, role == "AXSlider", let number = rawValue as? NSNumber {
            shownValue = number.stringValue
        }
        let description = TrollUIElementDescription(
            number: 0,
            role: role.replacingOccurrences(of: "AX", with: ""),
            label: elementLabel,
            value: shownValue,
            isEnabled: (values[7] as? NSNumber)?.boolValue ?? true,
            isFocused: (values[8] as? NSNumber)?.boolValue ?? false,
            isSelected: (values[9] as? NSNumber)?.boolValue ?? false,
            checkedValue: isToggle ? (rawValue as? NSNumber)?.intValue : nil,
            isExpanded: (values[10] as? NSNumber)?.boolValue,
            isProtected: isProtected
        )
        return (description, elementFrame)
    }

    /// Reads the visible, labeled elements of the app's front window as a
    /// numbered listing (bounded: 150 elements, 4,000 visited, depth 25, 3 s; see TrollUIElementWalkLimits).
    /// `query` keeps only the elements matching it (at most 20). Numbers stay
    /// tied to the exact elements read here; see TrollUIElementReference.checkNumber.
    static func listUIElements(applicationName: String?, query: String? = nil, limits: TrollUIElementWalkLimits = .standard) throws -> UIElementListing {
        guard let runningApplication = runningApplication(named: applicationName) else {
            throw UIAutomationError.applicationNotRunning(applicationName ?? "The frontmost app")
        }
        let shownApplicationName = runningApplication.localizedName ?? applicationName ?? "the app"
        let applicationElement = AXUIElementCreateApplication(runningApplication.processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, secondsPerAccessibilityCall)
        enableFullAccessibilityTree(for: applicationElement)

        // NOCA never substitutes another surface for the one asked for: no window, no listing.
        guard let windowElement = attribute(kAXFocusedWindowAttribute as String, of: applicationElement, as: AXUIElement.self)
                ?? attribute(kAXWindowsAttribute as String, of: applicationElement, as: [AXUIElement].self)?.first else {
            throw UIAutomationError.noOpenWindow(shownApplicationName)
        }
        let windowTitle = attribute(kAXTitleAttribute as String, of: windowElement, as: String.self)

        let readingDeadline = Date().addingTimeInterval(limits.secondsBudget)
        let roleAndChildrenAttributeNames = [kAXRoleAttribute as String, kAXChildrenAttribute as String]
        // The walk asks for an element's description and then its children; one call fetches both.
        var childrenOfLastDescribedElement: [AXUIElement] = []
        let walkResult = TrollUIElementWalk.walk(
            root: windowElement,
            limits: limits,
            query: query,
            describe: { element in
                AXUIElementSetMessagingTimeout(element, secondsPerAccessibilityCall)
                let roleAndChildren = attributeValues(roleAndChildrenAttributeNames, of: element)
                childrenOfLastDescribedElement = (roleAndChildren[1] as? [AXUIElement]) ?? []
                return describedElement(element, role: (roleAndChildren[0] as? String) ?? "")?.description
            },
            children: { _ in childrenOfLastDescribedElement },
            isPastDeadline: { Date() >= readingDeadline }
        )
        return UIElementListing(
            applicationName: shownApplicationName,
            processIdentifier: runningApplication.processIdentifier,
            windowTitle: windowTitle,
            entries: walkResult.kept.map { UIElementEntry(description: $0.description, element: $0.element) },
            listableCount: walkResult.listableCount,
            query: query,
            end: walkResult.end,
            skippedDeeperParts: walkResult.skippedDeeperParts
        )
    }

    /// The element's label as a listing would show it NOW; nil when the element no longer exists or is hidden.
    static func liveLabel(of elementEntry: UIElementEntry) -> String? {
        AXUIElementSetMessagingTimeout(elementEntry.element, secondsPerAccessibilityCall)
        guard let role = attribute(kAXRoleAttribute as String, of: elementEntry.element, as: String.self) else { return nil }
        return describedElement(elementEntry.element, role: role)?.description.label
    }

    /// Where the element is NOW (top-left screen coordinates); nil when it has no frame.
    static func liveFrame(of elementEntry: UIElementEntry) -> CGRect? {
        let elementFrame = frame(of: elementEntry.element)
        return elementFrame.width > 1 && elementFrame.height > 1 ? elementFrame : nil
    }

    // MARK: click_ui_element / set_text_field

    /// Presses the element (AXPress). Returns the element's current center so the
    /// caller can fall back to a real mouse click when the app ignores AXPress.
    static func press(_ elementEntry: UIElementEntry) -> (didPress: Bool, centerInTopLeftCoordinates: CGPoint?) {
        let pressResult = AXUIElementPerformAction(elementEntry.element, kAXPressAction as CFString)
        let elementCenter = liveFrame(of: elementEntry).map { CGPoint(x: $0.midX, y: $0.midY) }
        return (pressResult == .success, elementCenter)
    }

    static func setText(_ newText: String, into elementEntry: UIElementEntry) throws {
        AXUIElementSetAttributeValue(elementEntry.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let setResult = AXUIElementSetAttributeValue(elementEntry.element, kAXValueAttribute as CFString, newText as CFString)
        if setResult != .success {
            throw UIAutomationError.actionRefused("this field can't be filled directly (error \(setResult.rawValue)); click it and use type_text or paste_text")
        }
    }

    // MARK: click_menu_item

    /// Clicks a menu bar item by path, e.g. "File > New Window" or "View > Zoom In".
    static func clickMenuItem(applicationName: String?, menuPath: String) throws -> String {
        guard let runningApplication = runningApplication(named: applicationName) else {
            throw UIAutomationError.applicationNotRunning(applicationName ?? "The frontmost app")
        }
        runningApplication.activate()
        let menuTitles = menuPath.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !menuTitles.isEmpty else { throw UIAutomationError.nothingMatched("an empty menu path") }

        let applicationElement = AXUIElementCreateApplication(runningApplication.processIdentifier)
        guard var currentMenuElement = attribute(kAXMenuBarAttribute as String, of: applicationElement, as: AXUIElement.self) else {
            throw UIAutomationError.actionRefused("no menu bar")
        }
        for (menuLevel, menuTitle) in menuTitles.enumerated() {
            let childElements = menuChildren(of: currentMenuElement)
            guard let matchingMenuElement = childElements.first(where: { label(of: $0).localizedCaseInsensitiveCompare(menuTitle) == .orderedSame })
                    ?? childElements.first(where: { label(of: $0).localizedCaseInsensitiveContains(menuTitle) }) else {
                let availableTitles = childElements.map { label(of: $0) }.filter { !$0.isEmpty }.prefix(30).joined(separator: ", ")
                throw UIAutomationError.nothingMatched("menu \"\(menuTitle)\" (available: \(availableTitles))")
            }
            if menuLevel == menuTitles.count - 1 {
                let pressResult = AXUIElementPerformAction(matchingMenuElement, kAXPressAction as CFString)
                guard pressResult == .success else { throw UIAutomationError.actionRefused("menu item error \(pressResult.rawValue)") }
                return "Clicked menu \(menuTitles.joined(separator: " > ")) in \(runningApplication.localizedName ?? "the app")."
            }
            currentMenuElement = matchingMenuElement
        }
        throw UIAutomationError.nothingMatched(menuPath)
    }

    /// A menu bar item's items live inside its AXMenu child.
    private static func menuChildren(of menuElement: AXUIElement) -> [AXUIElement] {
        let directChildren = attribute(kAXChildrenAttribute as String, of: menuElement, as: [AXUIElement].self) ?? []
        if directChildren.count == 1,
           attribute(kAXRoleAttribute as String, of: directChildren[0], as: String.self) == "AXMenu" {
            return attribute(kAXChildrenAttribute as String, of: directChildren[0], as: [AXUIElement].self) ?? []
        }
        return directChildren
    }

    // MARK: Clipboard & paste

    static func clipboardText() -> String {
        NSPasteboard.general.string(forType: .string) ?? ""
    }

    static func setClipboardText(_ newText: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(newText, forType: .string)
    }

    /// Pastes text with cmd+v (fast and exact for long text, emoji, any
    /// language), then puts the user's previous clipboard back.
    static func pasteText(_ textToPaste: String, using computerActionExecutor: ComputerActionExecutor) async throws {
        let previousClipboardText = NSPasteboard.general.string(forType: .string)
        setClipboardText(textToPaste)
        try await Task.sleep(nanoseconds: 80_000_000)
        try computerActionExecutor.pressKeyCombination("cmd+v")
        try await Task.sleep(nanoseconds: 350_000_000)
        if let previousClipboardText {
            setClipboardText(previousClipboardText)
        }
    }

    // MARK: Drag

    /// Drags with the left mouse button between two points (top-left global coordinates),
    /// reporting visual cursor positions to `onStep` and restoring the user's cursor afterwards.
    static func drag(from startPoint: CGPoint, to endPoint: CGPoint, onStep: ((CGPoint) -> Void)? = nil) async {
        await ComputerActionExecutor.waitUntilUserMouseButtonsReleased()
        guard !Task.isCancelled else { return }

        let savedUserLocation = CGEvent(source: nil)?.location
        let eventSource = ComputerActionExecutor.makeZeroSuppressionEventSource()
        if let mouseDownEvent = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: startPoint, mouseButton: .left) {
            ComputerActionExecutor.postSyntheticEvent(mouseDownEvent)
        }
        onStep?(startPoint)
        let dragStepCount = 20
        for dragStepNumber in 1...dragStepCount {
            if Task.isCancelled { break }
            let dragProgress = Double(dragStepNumber) / Double(dragStepCount)
            let intermediatePoint = CGPoint(
                x: startPoint.x + (endPoint.x - startPoint.x) * dragProgress,
                y: startPoint.y + (endPoint.y - startPoint.y) * dragProgress
            )
            if let dragEvent = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDragged, mouseCursorPosition: intermediatePoint, mouseButton: .left) {
                ComputerActionExecutor.postSyntheticEvent(dragEvent)
            }
            onStep?(intermediatePoint)
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        if let mouseUpEvent = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: endPoint, mouseButton: .left) {
            ComputerActionExecutor.postSyntheticEvent(mouseUpEvent)
        }
        onStep?(endPoint)
        try? await Task.sleep(nanoseconds: 12_000_000)
        ComputerActionExecutor.restoreUserCursorIfNeeded(savedUserLocation, from: endPoint, using: eventSource)
    }

    // MARK: URLs, files, volume, quitting

    static func openURL(_ urlText: String, browserName: String?) async -> String {
        var normalizedURLText = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedURLText.contains("://") { normalizedURLText = "https://" + normalizedURLText }
        guard let targetURL = URL(string: normalizedURLText) else { return "Error: \"\(urlText)\" is not a valid URL." }
        if let browserName, !browserName.isEmpty,
           let browserApplicationURL = ComputerActionExecutor.findApplicationURL(named: browserName) {
            let openConfiguration = NSWorkspace.OpenConfiguration()
            openConfiguration.activates = true
            do {
                try await NSWorkspace.shared.open([targetURL], withApplicationAt: browserApplicationURL, configuration: openConfiguration)
                return "Opened \(normalizedURLText) in \(browserName)."
            } catch {
                return "Error: could not open in \(browserName): \(error.localizedDescription)"
            }
        }
        NSWorkspace.shared.open(targetURL)
        return "Opened \(normalizedURLText) in the default browser."
    }

    /// Spotlight search by file name (default) or by content.
    static func findFiles(query: String, searchInsideFiles: Bool, folderPath: String?) async -> String {
        let quotedQuery = "'" + query.replacingOccurrences(of: "'", with: "'\\''") + "'"
        var spotlightCommand = searchInsideFiles ? "mdfind \(quotedQuery)" : "mdfind -name \(quotedQuery)"
        if let folderPath, !folderPath.isEmpty {
            let expandedFolderPath = (folderPath as NSString).expandingTildeInPath
            spotlightCommand += " -onlyin '" + expandedFolderPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        spotlightCommand += " | grep -v -E '/(node_modules|\\.git|Library/Caches)/' | head -40"
        return await TrollAgent.runShellCommand(spotlightCommand, timeoutInSeconds: 20)
    }

    /// 0–100. Uses AppleScript in-process (not run_shell), since changing the
    /// volume is harmless and shouldn't trigger a permission question.
    static func setOutputVolume(percent requestedPercent: Int) -> String {
        let clampedPercent = min(max(requestedPercent, 0), 100)
        let volumeScript = NSAppleScript(source: "set volume output volume \(clampedPercent)")
        var scriptError: NSDictionary?
        volumeScript?.executeAndReturnError(&scriptError)
        if let scriptError { return "Error: \(scriptError)" }
        return "Volume set to \(clampedPercent)%."
    }

    static func quitApplication(named applicationName: String) -> String {
        guard let runningApplication = runningApplication(named: applicationName) else {
            return "\(applicationName) is not running."
        }
        return runningApplication.terminate()
            ? "Asked \(runningApplication.localizedName ?? applicationName) to quit (it may ask to save)."
            : "Could not quit \(applicationName)."
    }
}
