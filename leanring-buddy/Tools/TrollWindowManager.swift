//
//  TrollWindowManager.swift
//  leanring-buddy
//
//  Window & browser-tab control for the agent through:
//    - macOS Accessibility API (AXUIElement) for current-Space windows
//    - CoreGraphics CGWindowListCopyWindowInfo for windows across ALL Spaces / Stage Manager
//    - NSWorkspace for running regular applications & Space activation
//    - In-process Apple Events (NSAppleScript) for instant browser tab listing,
//      tab switching, and cross-Space browser window positioning.
//
//  Screens are numbered left to right, the same as the agent's screenshot tool.
//

import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
enum TrollWindowManager {
    struct WindowDescription: Equatable {
        let applicationName: String
        let windowTitle: String
        let screenNumber: Int?
        let frameInTopLeftCoordinates: CGRect
        let isMinimized: Bool
        let isFullScreen: Bool
        let isOnCurrentSpace: Bool
        let processIdentifier: pid_t
    }

    struct BrowserTabEntry: Equatable {
        let browserName: String
        let windowIndex: Int
        let tabIndex: Int
        let isActive: Bool
        let title: String
        let url: String
        let screenNumber: Int?
    }

    enum WindowManagerError: LocalizedError {
        case applicationNotRunning(String)
        case noWindow(String)
        case screenDoesNotExist(Int, Int)
        case accessibilityRefused(String)
        case tabNotFound(String)
        case automationRefused(String)

        var errorDescription: String? {
            switch self {
            case .applicationNotRunning(let applicationName): return "\(applicationName) is not running. Open it first."
            case .noWindow(let applicationName): return "\(applicationName) has no controllable window (it may have no open windows or be hidden in another Space)."
            case .screenDoesNotExist(let screenNumber, let screenCount): return "There is no screen \(screenNumber); this Mac has \(screenCount) screen(s)."
            case .accessibilityRefused(let detail): return "macOS refused the window change (\(detail))."
            case .tabNotFound(let query): return "No matching browser tab found\(query.isEmpty ? "" : " for \"\(query)\"")."
            case .automationRefused(let detail): return "macOS refused browser automation (\(detail))."
            }
        }
    }

    // MARK: Screens & Pure Geometry Helpers

    /// Full frames of all connected screens ordered left-to-right in top-left global coordinates.
    static func fullScreenFramesLeftToRight() -> [CGRect] {
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        return TrollAgent.displaysLeftToRight().map { display in
            CGRect(
                x: display.frame.minX,
                y: primaryScreenHeight - display.frame.maxY,
                width: display.frame.width,
                height: display.frame.height
            )
        }
    }

    /// Usable area (without menu bar and Dock) of each screen, numbered left
    /// to right, in top-left-origin coordinates (what the Accessibility API uses).
    static func usableScreenFramesLeftToRight() -> [CGRect] {
        let primaryScreenHeight = NSScreen.screens.first?.frame.height ?? 0
        return TrollAgent.displaysLeftToRight().map { display in
            let visibleFrame = display.visibleFrame
            return CGRect(
                x: visibleFrame.minX,
                y: primaryScreenHeight - visibleFrame.maxY,
                width: visibleFrame.width,
                height: visibleFrame.height
            )
        }
    }

    static func screenNumber(containing frameInTopLeftCoordinates: CGRect) -> Int? {
        screenNumber(containing: frameInTopLeftCoordinates, fullScreenFrames: fullScreenFramesLeftToRight())
    }

    /// Pure screen matcher: checks center containment first, then largest non-empty
    /// intersection (so edge-hugging windows still resolve cleanly, while genuine off-Space /
    /// Stage Manager staging coordinates such as x=2900 remain `nil`).
    nonisolated static func screenNumber(
        containing frameInTopLeftCoordinates: CGRect,
        fullScreenFrames: [CGRect]
    ) -> Int? {
        guard !fullScreenFrames.isEmpty else { return nil }
        let windowCenter = CGPoint(x: frameInTopLeftCoordinates.midX, y: frameInTopLeftCoordinates.midY)
        if let exactIndex = fullScreenFrames.firstIndex(where: { $0.contains(windowCenter) }) {
            return exactIndex + 1
        }
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (index, displayFrame) in fullScreenFrames.enumerated() {
            let overlap = frameInTopLeftCoordinates.intersection(displayFrame)
            guard !overlap.isNull && !overlap.isEmpty else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestIndex = index
            }
        }
        return bestIndex.map { $0 + 1 }
    }

    /// Combines current-Space AX windows with off-Space/Stage-Manager CG windows without duplicates.
    nonisolated static func mergeWindowDescriptions(
        axWindows: [WindowDescription],
        cgSupplementaryWindows: [WindowDescription]
    ) -> [WindowDescription] {
        var merged = axWindows
        for cgWindow in cgSupplementaryWindows {
            let duplicatesExistingAXWindow = axWindows.contains { axWindow in
                guard axWindow.processIdentifier == cgWindow.processIdentifier else { return false }
                let sameTitle = !cgWindow.windowTitle.isEmpty && axWindow.windowTitle == cgWindow.windowTitle
                let similarFrame = abs(axWindow.frameInTopLeftCoordinates.minX - cgWindow.frameInTopLeftCoordinates.minX) <= 24
                    && abs(axWindow.frameInTopLeftCoordinates.minY - cgWindow.frameInTopLeftCoordinates.minY) <= 24
                    && abs(axWindow.frameInTopLeftCoordinates.width - cgWindow.frameInTopLeftCoordinates.width) <= 24
                    && abs(axWindow.frameInTopLeftCoordinates.height - cgWindow.frameInTopLeftCoordinates.height) <= 24
                return sameTitle || similarFrame
            }
            if !duplicatesExistingAXWindow {
                merged.append(cgWindow)
            }
        }
        return merged
    }

    nonisolated static func formattedWindowLine(_ windowDescription: WindowDescription) -> String {
        var stateFlags: [String] = []
        if windowDescription.isMinimized { stateFlags.append("minimized") }
        if windowDescription.isFullScreen { stateFlags.append("fullscreen") }
        if !windowDescription.isOnCurrentSpace { stateFlags.append("other Space / Stage Manager") }
        let locationText = windowDescription.screenNumber.map { "screen \($0)" } ?? "other Space"
        let flagSuffix = stateFlags.isEmpty ? "" : " [\(stateFlags.joined(separator: ", "))]"
        let displayTitle = windowDescription.windowTitle.isEmpty
            ? "(untitled)"
            : String(windowDescription.windowTitle.prefix(80))
        return "\(windowDescription.applicationName) — \"\(displayTitle)\" — \(locationText)\(flagSuffix) — \(Int(windowDescription.frameInTopLeftCoordinates.width))x\(Int(windowDescription.frameInTopLeftCoordinates.height))"
    }

    nonisolated static func appleScriptBoundsList(for frameInTopLeftCoordinates: CGRect) -> [Int] {
        [
            Int(frameInTopLeftCoordinates.minX.rounded()),
            Int(frameInTopLeftCoordinates.minY.rounded()),
            Int(frameInTopLeftCoordinates.maxX.rounded()),
            Int(frameInTopLeftCoordinates.maxY.rounded())
        ]
    }

    // MARK: Finding Applications & Windows

    nonisolated static func candidateNormalizedAppNames(for requestedName: String) -> [String] {
        let baseNormalized = ComputerActionExecutor.normalizeApplicationName(requestedName)
        let aliases: [String: [String]] = [
            "vscode": ["code", "visualstudiocode"],
            "visualstudiocode": ["code"],
            "chrome": ["googlechrome"],
            "edge": ["microsoftedge"],
            "teams": ["microsoftteams", "msteams"],
            "word": ["microsoftword"],
            "outlook": ["microsoftoutlook"]
        ]
        return [baseNormalized] + (aliases[baseNormalized] ?? [])
    }

    static func runningApplication(named applicationName: String) -> NSRunningApplication? {
        let candidateNames = candidateNormalizedAppNames(for: applicationName)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.first { runningApplication in
            guard runningApplication.processIdentifier != ownPID,
                  runningApplication.activationPolicy == .regular,
                  let localizedName = runningApplication.localizedName else { return false }
            let normalizedRunningName = ComputerActionExecutor.normalizeApplicationName(localizedName)
            return candidateNames.contains { candidate in
                normalizedRunningName == candidate
                    || normalizedRunningName.contains(candidate)
                    || candidate.contains(normalizedRunningName)
            }
        }
    }

    private static func accessibilityWindows(of runningApplication: NSRunningApplication) -> [AXUIElement] {
        let applicationElement = AXUIElementCreateApplication(runningApplication.processIdentifier)
        var windowsValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(applicationElement, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windowElements = windowsValue as? [AXUIElement] else { return [] }
        // Only real windows (skip sheets, popovers and other helper elements).
        return windowElements.filter { windowElement in
            var subroleValue: CFTypeRef?
            AXUIElementCopyAttributeValue(windowElement, kAXSubroleAttribute as CFString, &subroleValue)
            let subrole = subroleValue as? String
            return subrole == nil || subrole == (kAXStandardWindowSubrole as String) || subrole == "AXDialog"
        }
    }

    private static func frame(of windowElement: AXUIElement) -> CGRect {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        var windowPosition = CGPoint.zero
        var windowSize = CGSize.zero
        if AXUIElementCopyAttributeValue(windowElement, kAXPositionAttribute as CFString, &positionValue) == .success,
           let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID() {
            AXValueGetValue(positionValue as! AXValue, .cgPoint, &windowPosition)
        }
        if AXUIElementCopyAttributeValue(windowElement, kAXSizeAttribute as CFString, &sizeValue) == .success,
           let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID() {
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &windowSize)
        }
        return CGRect(origin: windowPosition, size: windowSize)
    }

    private static func stringAttribute(_ attributeName: String, of windowElement: AXUIElement) -> String {
        var attributeValue: CFTypeRef?
        AXUIElementCopyAttributeValue(windowElement, attributeName as CFString, &attributeValue)
        return (attributeValue as? String) ?? ""
    }

    private static func boolAttribute(_ attributeName: String, of windowElement: AXUIElement) -> Bool {
        var attributeValue: CFTypeRef?
        AXUIElementCopyAttributeValue(windowElement, attributeName as CFString, &attributeValue)
        return (attributeValue as? Bool) ?? false
    }

    private static func matchingAXWindow(
        in windowElements: [AXUIElement],
        titleFragment: String?
    ) -> AXUIElement? {
        guard !windowElements.isEmpty else { return nil }
        if let titleFragment, !titleFragment.isEmpty,
           let matchingWindow = windowElements.first(where: {
               stringAttribute(kAXTitleAttribute as String, of: $0).localizedCaseInsensitiveContains(titleFragment)
           }) {
            return matchingWindow
        }
        return windowElements[0]
    }

    /// Surfaces an app from another Space / Stage Manager / hidden state so macOS
    /// exposes its AX window(s) for programmatic moving or resizing.
    private static func resolveTargetWindow(
        applicationName: String,
        titleFragment: String?
    ) async throws -> (NSRunningApplication, AXUIElement?) {
        guard let runningApplication = runningApplication(named: applicationName) else {
            throw WindowManagerError.applicationNotRunning(applicationName)
        }

        let initialWindows = accessibilityWindows(of: runningApplication)
        if let matchingInitial = matchingAXWindow(in: initialWindows, titleFragment: titleFragment) {
            if titleFragment == nil || titleFragment?.isEmpty == true
                || stringAttribute(kAXTitleAttribute as String, of: matchingInitial).localizedCaseInsensitiveContains(titleFragment ?? "") {
                return (runningApplication, matchingInitial)
            }
        }

        // Window may be in another Space, Stage Manager group, or hidden app.
        if runningApplication.isHidden {
            runningApplication.unhide()
        }
        runningApplication.activate(options: .activateAllWindows)

        for attempt in 0..<12 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if attempt == 3, accessibilityWindows(of: runningApplication).isEmpty,
               let bundleURL = runningApplication.bundleURL {
                let openConfig = NSWorkspace.OpenConfiguration()
                openConfig.activates = true
                _ = try? await NSWorkspace.shared.openApplication(at: bundleURL, configuration: openConfig)
            }
            let surfacedWindows = accessibilityWindows(of: runningApplication)
            if let foundWindow = matchingAXWindow(in: surfacedWindows, titleFragment: titleFragment) {
                return (runningApplication, foundWindow)
            }
        }
        return (runningApplication, nil)
    }

    // MARK: Listing Windows Across All Spaces

    static func listWindows() -> [WindowDescription] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ownPID
        }
        let regularAppByPID = Dictionary(uniqueKeysWithValues: regularApps.map { ($0.processIdentifier, $0) })
        let fullFrames = fullScreenFramesLeftToRight()

        let axWindows = regularApps.flatMap { runningApplication -> [WindowDescription] in
            accessibilityWindows(of: runningApplication).map { windowElement in
                let windowFrame = frame(of: windowElement)
                return WindowDescription(
                    applicationName: runningApplication.localizedName ?? "?",
                    windowTitle: stringAttribute(kAXTitleAttribute as String, of: windowElement),
                    screenNumber: screenNumber(containing: windowFrame, fullScreenFrames: fullFrames),
                    frameInTopLeftCoordinates: windowFrame,
                    isMinimized: boolAttribute(kAXMinimizedAttribute as String, of: windowElement),
                    isFullScreen: boolAttribute("AXFullScreen", of: windowElement),
                    isOnCurrentSpace: true,
                    processIdentifier: runningApplication.processIdentifier
                )
            }
        }

        // CoreGraphics sees windows in OTHER macOS Spaces and inactive Stage Manager groups
        // where kAXWindowsAttribute returns [].
        let ignoredOwners: Set<String> = [
            "WindowManager", "Dock", "ControlCenter", "NotificationCenter",
            "CursorUIViewService", "Open and Save Panel Service", "QuickLookUIService"
        ]
        var cgSupplementaryWindows: [WindowDescription] = []
        if let cgWindowList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for info in cgWindowList {
                guard (info[kCGWindowLayer as String] as? Int) == 0,
                      let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                      ownerPID != ownPID,
                      let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                      let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                      bounds.width >= 200, bounds.height >= 190 else { continue }

                let ownerName = (info[kCGWindowOwnerName as String] as? String)
                    ?? regularAppByPID[ownerPID]?.localizedName
                    ?? "?"
                if ignoredOwners.contains(ownerName) { continue }
                // Include regular GUI apps (plus anything named explicitly with real window bounds).
                guard regularAppByPID[ownerPID] != nil else { continue }

                let title = (info[kCGWindowName as String] as? String) ?? ""
                let matchedScreen = screenNumber(containing: bounds, fullScreenFrames: fullFrames)
                let onScreen = (info[kCGWindowIsOnscreen as String] as? Bool) ?? false
                cgSupplementaryWindows.append(WindowDescription(
                    applicationName: regularAppByPID[ownerPID]?.localizedName ?? ownerName,
                    windowTitle: title,
                    screenNumber: matchedScreen,
                    frameInTopLeftCoordinates: bounds,
                    isMinimized: false,
                    isFullScreen: false,
                    isOnCurrentSpace: onScreen && matchedScreen != nil,
                    processIdentifier: ownerPID
                ))
            }
        }

        return mergeWindowDescriptions(axWindows: axWindows, cgSupplementaryWindows: cgSupplementaryWindows)
    }

    static func formattedWindowsAndAppsReport() -> String {
        let windows = listWindows()
        let windowLines = windows.prefix(60).map { formattedWindowLine($0) }
        let windowPIDs = Set(windows.map(\.processIdentifier))
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let appsWithoutListedWindows = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID && !windowPIDs.contains($0.processIdentifier) }
            .compactMap { app -> String? in
                guard let name = app.localizedName else { return nil }
                return app.isHidden ? "\(name) (hidden)" : name
            }

        var parts: [String] = []
        if !windowLines.isEmpty {
            parts.append("Open windows (across all Spaces & displays):\n" + windowLines.joined(separator: "\n"))
        } else {
            parts.append("No open windows detected (check Accessibility / Screen Recording permission for Troll if unexpected).")
        }
        if !appsWithoutListedWindows.isEmpty {
            parts.append("Other running apps with no open window: " + appsWithoutListedWindows.joined(separator: ", "))
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: Placement & Moving

    /// Where a window lands on the target screen.
    static func targetFrame(for placement: String, on usableScreenFrame: CGRect, currentWindowSize: CGSize) -> CGRect {
        switch placement.lowercased() {
        case "left", "left half":
            return CGRect(x: usableScreenFrame.minX, y: usableScreenFrame.minY, width: usableScreenFrame.width / 2, height: usableScreenFrame.height)
        case "right", "right half":
            return CGRect(x: usableScreenFrame.midX, y: usableScreenFrame.minY, width: usableScreenFrame.width / 2, height: usableScreenFrame.height)
        case "center":
            let centeredWidth = min(max(currentWindowSize.width, 600), usableScreenFrame.width)
            let centeredHeight = min(max(currentWindowSize.height, 450), usableScreenFrame.height)
            return CGRect(x: usableScreenFrame.midX - centeredWidth / 2, y: usableScreenFrame.midY - centeredHeight / 2,
                          width: centeredWidth, height: centeredHeight)
        default: // "fill" / "maximize"
            return usableScreenFrame
        }
    }

    static func moveWindow(
        applicationName: String,
        titleFragment: String?,
        toScreenNumber targetScreenNumber: Int,
        placement: String
    ) async throws -> String {
        let usableScreenFrames = usableScreenFramesLeftToRight()
        guard (1...max(usableScreenFrames.count, 1)).contains(targetScreenNumber), targetScreenNumber <= usableScreenFrames.count else {
            throw WindowManagerError.screenDoesNotExist(targetScreenNumber, usableScreenFrames.count)
        }
        let (runningApplication, resolvedWindowElement) = try await resolveTargetWindow(
            applicationName: applicationName,
            titleFragment: titleFragment
        )
        let displayName = runningApplication.localizedName ?? applicationName
        let destinationUsableFrame = usableScreenFrames[targetScreenNumber - 1]

        if let windowElement = resolvedWindowElement {
            // Exit minimized / fullscreen state before repositioning across displays.
            if boolAttribute(kAXMinimizedAttribute as String, of: windowElement) {
                AXUIElementSetAttributeValue(windowElement, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            if boolAttribute("AXFullScreen", of: windowElement) {
                AXUIElementSetAttributeValue(windowElement, "AXFullScreen" as CFString, kCFBooleanFalse)
                try await Task.sleep(nanoseconds: 700_000_000)
            }

            let newFrame = targetFrame(for: placement, on: destinationUsableFrame, currentWindowSize: frame(of: windowElement).size)
            try setFrame(newFrame, of: windowElement)
            runningApplication.activate(options: .activateAllWindows)
            try await Task.sleep(nanoseconds: 120_000_000)

            let finalFrame = frame(of: windowElement)
            let landedScreen = screenNumber(containing: finalFrame)
            if landedScreen == targetScreenNumber {
                return "Moved \(displayName) to screen \(targetScreenNumber) (\(placement)). It is now at x=\(Int(finalFrame.minX)) y=\(Int(finalFrame.minY)), \(Int(finalFrame.width))x\(Int(finalFrame.height)), on screen \(landedScreen.map(String.init) ?? "?")."
            }
            // Retry via browser AppleEvents if AX placement stayed clamped on old Space/screen.
            if let appleScriptMoved = try moveScriptableAppWindowIfSupported(
                applicationDisplayName: displayName,
                targetFrame: newFrame,
                targetScreenNumber: targetScreenNumber,
                placement: placement,
                titleFragment: titleFragment
            ) {
                return appleScriptMoved
            }
            return "Moved \(displayName) toward screen \(targetScreenNumber) (\(placement)); current bounds x=\(Int(finalFrame.minX)) y=\(Int(finalFrame.minY)), \(Int(finalFrame.width))x\(Int(finalFrame.height)) (screen \(landedScreen.map(String.init) ?? "?"))."
        }

        // No AX window surfaced (likely off-Space browser); try Apple Events directly.
        let fallbackFrame = targetFrame(for: placement, on: destinationUsableFrame, currentWindowSize: destinationUsableFrame.size)
        if let appleScriptMoved = try moveScriptableAppWindowIfSupported(
            applicationDisplayName: displayName,
            targetFrame: fallbackFrame,
            targetScreenNumber: targetScreenNumber,
            placement: placement,
            titleFragment: titleFragment
        ) {
            runningApplication.activate(options: .activateAllWindows)
            return appleScriptMoved
        }

        throw WindowManagerError.noWindow(displayName)
    }

    /// Position, then size, then position again: moving across screens of
    /// different sizes can otherwise leave the window clamped to the old screen.
    private static func setFrame(_ newFrame: CGRect, of windowElement: AXUIElement) throws {
        var newPosition = newFrame.origin
        var newSize = newFrame.size
        guard let positionValue = AXValueCreate(.cgPoint, &newPosition),
              let sizeValue = AXValueCreate(.cgSize, &newSize) else {
            throw WindowManagerError.accessibilityRefused("could not build position/size")
        }
        let firstPositionResult = AXUIElementSetAttributeValue(windowElement, kAXPositionAttribute as CFString, positionValue)
        AXUIElementSetAttributeValue(windowElement, kAXSizeAttribute as CFString, sizeValue)
        AXUIElementSetAttributeValue(windowElement, kAXPositionAttribute as CFString, positionValue)
        if firstPositionResult != .success {
            throw WindowManagerError.accessibilityRefused("error \(firstPositionResult.rawValue); is Accessibility permission on for Troll?")
        }
    }

    static func setWindowState(applicationName: String, titleFragment: String?, state requestedState: String) async throws -> String {
        let (runningApplication, resolvedWindowElement) = try await resolveTargetWindow(
            applicationName: applicationName,
            titleFragment: titleFragment
        )
        let applicationDisplayName = runningApplication.localizedName ?? applicationName
        guard let windowElement = resolvedWindowElement else {
            throw WindowManagerError.noWindow(applicationDisplayName)
        }
        switch requestedState.lowercased() {
        case "minimize", "minimise", "hide":
            AXUIElementSetAttributeValue(windowElement, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            return "Minimized \(applicationDisplayName)."
        case "restore", "unminimize", "show":
            AXUIElementSetAttributeValue(windowElement, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            runningApplication.activate(options: .activateAllWindows)
            return "Restored \(applicationDisplayName)."
        case "fullscreen", "full screen":
            AXUIElementSetAttributeValue(windowElement, "AXFullScreen" as CFString, kCFBooleanTrue)
            return "\(applicationDisplayName) is now full screen."
        case "exit fullscreen", "exit full screen":
            AXUIElementSetAttributeValue(windowElement, "AXFullScreen" as CFString, kCFBooleanFalse)
            return "\(applicationDisplayName) left full screen."
        case "maximize", "maximise", "fill":
            let currentScreenNumber = screenNumber(containing: frame(of: windowElement)) ?? 1
            return try await moveWindow(applicationName: applicationName, titleFragment: titleFragment, toScreenNumber: currentScreenNumber, placement: "fill")
        default:
            return "Unknown state \"\(requestedState)\". Use minimize, restore, maximize, fullscreen or exit fullscreen."
        }
    }

    /// Opens a NEW browser window (optionally with a URL) and puts it on the
    /// requested screen. Works for Chrome, Safari, Arc, Brave, Edge, Firefox.
    static func openBrowserWindow(browserName: String, url: String?, screenNumber targetScreenNumber: Int?, placement: String) async throws -> String {
        let requestedURL = (url?.isEmpty == false) ? url! : "about:blank"
        let isSafari = ComputerActionExecutor.normalizeApplicationName(browserName).contains("safari")
        let openCommand = isSafari
            ? "open -a \"Safari\" \(shellQuoted(requestedURL))"
            : "open -na \(shellQuoted(browserName)) --args --new-window \(shellQuoted(requestedURL))"
        let openOutput = await TrollAgent.runShellCommand(openCommand, timeoutInSeconds: 20)
        guard openOutput.hasPrefix("exit code 0") else {
            return "Could not open \(browserName): \(openOutput.prefix(200))"
        }
        // The new window becomes the browser's front window after a moment.
        try await Task.sleep(nanoseconds: 1_500_000_000)
        guard let targetScreenNumber else { return "Opened a new \(browserName) window." }
        let moveResult = try await moveWindow(applicationName: browserName, titleFragment: nil, toScreenNumber: targetScreenNumber, placement: placement)
        return "Opened a new \(browserName) window. \(moveResult)"
    }

    // MARK: Browser Tabs & AppleEvents Automation

    private static let supportedChromiumBrowsers = ["Google Chrome", "Brave Browser", "Microsoft Edge", "Arc"]

    private static func browserDisplayNames(requested browserName: String?) -> [String] {
        let supportedAll = supportedChromiumBrowsers + ["Safari"]
        if let browserName, !browserName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let candidates = candidateNormalizedAppNames(for: browserName)
            if let matched = supportedAll.first(where: { supported in
                let norm = ComputerActionExecutor.normalizeApplicationName(supported)
                return candidates.contains(where: { norm == $0 || norm.contains($0) || $0.contains(norm) })
            }) {
                return runningApplication(named: matched) != nil ? [matched] : []
            }
            return runningApplication(named: browserName).flatMap(\.localizedName).map { [$0] } ?? []
        }
        return supportedAll.filter { runningApplication(named: $0) != nil }
    }

    private static func runAppleScript(_ scriptSource: String) throws -> String {
        guard let script = NSAppleScript(source: scriptSource) else {
            throw WindowManagerError.automationRefused("could not compile AppleScript")
        }
        var scriptError: NSDictionary?
        let descriptor = script.executeAndReturnError(&scriptError)
        if let scriptError {
            let code = (scriptError[NSAppleScript.errorNumber] as? Int) ?? -1
            let message = (scriptError[NSAppleScript.errorMessage] as? String) ?? "\(scriptError)"
            if code == -1743 {
                throw WindowManagerError.automationRefused("Automation permission denied (-1743). Allow Troll in System Settings → Privacy & Security → Automation.")
            }
            throw WindowManagerError.automationRefused("\(message) (\(code))")
        }
        return descriptor.stringValue ?? ""
    }

    private static func moveScriptableAppWindowIfSupported(
        applicationDisplayName: String,
        targetFrame: CGRect,
        targetScreenNumber: Int,
        placement: String,
        titleFragment: String?
    ) throws -> String? {
        let isChromium = supportedChromiumBrowsers.contains(where: {
            ComputerActionExecutor.normalizeApplicationName($0) == ComputerActionExecutor.normalizeApplicationName(applicationDisplayName)
        })
        let isSafari = ComputerActionExecutor.normalizeApplicationName(applicationDisplayName).contains("safari")
        guard isChromium || isSafari else { return nil }

        let bounds = appleScriptBoundsList(for: targetFrame)
        let escapedApp = appleScriptEscaped(applicationDisplayName)
        let boundsLiteral = "{\(bounds[0]), \(bounds[1]), \(bounds[2]), \(bounds[3])}"
        let safeFragment = appleScriptEscaped(titleFragment ?? "")

        let script: String
        if safeFragment.isEmpty {
            script = """
            tell application "\(escapedApp)"
                if (count of windows) is 0 then error "no window"
                set index of window 1 to 1
                set bounds of window 1 to \(boundsLiteral)
                activate
                set b to bounds of window 1
                return (item 1 of b as text) & "," & (item 2 of b as text) & "," & (item 3 of b as text) & "," & (item 4 of b as text)
            end tell
            """
        } else {
            script = """
            tell application "\(escapedApp)"
                if (count of windows) is 0 then error "no window"
                set targetWin to window 1
                repeat with w in windows
                    if (name of w as text) contains "\(safeFragment)" then
                        set targetWin to w
                        exit repeat
                    end if
                end repeat
                set index of targetWin to 1
                set bounds of targetWin to \(boundsLiteral)
                activate
                set b to bounds of targetWin
                return (item 1 of b as text) & "," & (item 2 of b as text) & "," & (item 3 of b as text) & "," & (item 4 of b as text)
            end tell
            """
        }

        let boundsCSV = try runAppleScript(script)
        return "Moved \(applicationDisplayName) to screen \(targetScreenNumber) (\(placement)) via browser automation (bounds \(boundsCSV))."
    }

    /// Reads all open tabs (title, URL, active marker, window index & screen) across
    /// running browsers without taking screenshots or switching tabs.
    static func listBrowserTabEntries(browserName: String?) throws -> [BrowserTabEntry] {
        let browsers = browserDisplayNames(requested: browserName)
        guard !browsers.isEmpty else { return [] }

        let fullFrames = fullScreenFramesLeftToRight()
        var collected: [BrowserTabEntry] = []

        for browser in browsers {
            let isSafari = ComputerActionExecutor.normalizeApplicationName(browser).contains("safari")
            let escapedBrowser = appleScriptEscaped(browser)
            let script: String
            if isSafari {
                script = """
                set sep to (character id 31)
                set nl to linefeed
                tell application "\(escapedBrowser)"
                    set outText to ""
                    repeat with wIdx from 1 to (count of windows)
                        set w to window wIdx
                        set b to bounds of w
                        set bTxt to ((item 1 of b) as text) & "," & ((item 2 of b) as text) & "," & ((item 3 of b) as text) & "," & ((item 4 of b) as text)
                        set curUrl to ""
                        try
                            set curUrl to (URL of current tab of w) as text
                        end try
                        repeat with tIdx from 1 to (count of tabs of w)
                            set t to tab tIdx of w
                            set tName to ""
                            set tUrl to ""
                            try
                                set tName to (name of t) as text
                            end try
                            try
                                set tUrl to (URL of t) as text
                            end try
                            set isAct to "0"
                            if curUrl is not "" and tUrl is curUrl then set isAct to "1"
                            set outText to outText & (wIdx as text) & sep & (tIdx as text) & sep & isAct & sep & bTxt & sep & tName & sep & tUrl & nl
                        end repeat
                    end repeat
                    return outText
                end tell
                """
            } else {
                script = """
                set sep to (character id 31)
                set nl to linefeed
                tell application "\(escapedBrowser)"
                    set outText to ""
                    repeat with wIdx from 1 to (count of windows)
                        set w to window wIdx
                        set b to bounds of w
                        set bTxt to ((item 1 of b) as text) & "," & ((item 2 of b) as text) & "," & ((item 3 of b) as text) & "," & ((item 4 of b) as text)
                        set activeIdx to 0
                        try
                            set activeIdx to active tab index of w
                        end try
                        repeat with tIdx from 1 to (count of tabs of w)
                            set t to tab tIdx of w
                            set tTitle to ""
                            set tUrl to ""
                            try
                                set tTitle to (title of t) as text
                            end try
                            try
                                set tUrl to (URL of t) as text
                            end try
                            set isAct to "0"
                            if tIdx is activeIdx then set isAct to "1"
                            set outText to outText & (wIdx as text) & sep & (tIdx as text) & sep & isAct & sep & bTxt & sep & tTitle & sep & tUrl & nl
                        end repeat
                    end repeat
                    return outText
                end tell
                """
            }
            // The tab list is read at the start of every task, so a browser
            // that is frozen must not freeze Troll: give up after 4 seconds
            // (AppleScript's default would wait 2 minutes).
            let rawOutput = try runAppleScript("with timeout of 4 seconds\n\(script)\nend timeout")
            let separator = Character(UnicodeScalar(31))
            for line in rawOutput.split(separator: "\n", omittingEmptySubsequences: true) {
                let parts = line.split(separator: separator, omittingEmptySubsequences: false).map(String.init)
                guard parts.count >= 6,
                      let wIdx = Int(parts[0]),
                      let tIdx = Int(parts[1]) else { continue }
                let isActive = parts[2] == "1"
                let nums = parts[3].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                let winScreen: Int?
                if nums.count == 4 {
                    let rect = CGRect(x: nums[0], y: nums[1], width: max(1, nums[2] - nums[0]), height: max(1, nums[3] - nums[1]))
                    winScreen = screenNumber(containing: rect, fullScreenFrames: fullFrames)
                } else {
                    winScreen = nil
                }
                collected.append(BrowserTabEntry(
                    browserName: browser,
                    windowIndex: wIdx,
                    tabIndex: tIdx,
                    isActive: isActive,
                    title: parts[4].trimmingCharacters(in: .whitespacesAndNewlines),
                    url: parts[5].trimmingCharacters(in: .whitespacesAndNewlines),
                    screenNumber: winScreen
                ))
            }
        }
        return collected
    }

    nonisolated static func filteredBrowserTabs(_ entries: [BrowserTabEntry], query: String?) -> [BrowserTabEntry] {
        guard let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return entries
        }
        return entries.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.url.localizedCaseInsensitiveContains(query)
        }
    }

    nonisolated static func matchingBrowserTab(
        in entries: [BrowserTabEntry],
        query: String?,
        windowIndex: Int?,
        tabIndex: Int?
    ) -> BrowserTabEntry? {
        if let tabIndex {
            let targetWindow = windowIndex ?? entries.first?.windowIndex ?? 1
            if let byIndex = entries.first(where: { $0.windowIndex == targetWindow && $0.tabIndex == tabIndex }) {
                return byIndex
            }
            if let fallbackByTab = entries.first(where: { $0.tabIndex == tabIndex }) {
                return fallbackByTab
            }
        }
        guard let query = query?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return nil
        }
        return entries.first(where: { $0.title.localizedCaseInsensitiveCompare(query) == .orderedSame })
            ?? entries.first(where: { $0.title.localizedCaseInsensitiveContains(query) })
            ?? entries.first(where: { $0.url.localizedCaseInsensitiveContains(query) })
    }

    static func formattedBrowserTabsReport(browserName: String?, filterQuery: String?) -> String {
        do {
            let allEntries = try listBrowserTabEntries(browserName: browserName)
            guard !allEntries.isEmpty else {
                let scope = browserName?.isEmpty == false ? browserName! : "Chrome, Safari, Brave, Edge, or Arc"
                return "No running browser tabs found for \(scope)."
            }
            let matching = filteredBrowserTabs(allEntries, query: filterQuery)
            guard !matching.isEmpty else {
                return "Found \(allEntries.count) open tabs, but none matched \"\(filterQuery ?? "")\"."
            }
            let header = "Open browser tabs (\(matching.count)\(matching.count == allEntries.count ? "" : " of \(allEntries.count)")):"
            let lines = matching.prefix(80).map { tab in
                let activeTag = tab.isActive ? " [ACTIVE]" : ""
                let screenTag = tab.screenNumber.map { "screen \($0)" } ?? "other Space"
                let title = tab.title.isEmpty ? "(untitled)" : String(tab.title.prefix(80))
                let url = String(tab.url.prefix(120))
                return "[\(tab.browserName) W\(tab.windowIndex).T\(tab.tabIndex) · \(screenTag)]\(activeTag) \(title) | \(url)"
            }
            return ([header] + lines).joined(separator: "\n")
        } catch {
            return "Could not list browser tabs: \(error.localizedDescription)"
        }
    }

    static func switchBrowserTab(
        browserName: String?,
        tabQuery: String?,
        windowIndex: Int?,
        tabIndex: Int?,
        moveToScreen: Int?,
        placement: String,
        openInNewWindow: Bool
    ) async throws -> String {
        let allEntries = try listBrowserTabEntries(browserName: browserName)
        guard let match = matchingBrowserTab(in: allEntries, query: tabQuery, windowIndex: windowIndex, tabIndex: tabIndex) else {
            throw WindowManagerError.tabNotFound(tabQuery ?? "")
        }

        if openInNewWindow && !match.url.isEmpty && !match.url.hasPrefix("chrome://newtab") {
            let result = try await openBrowserWindow(
                browserName: match.browserName,
                url: match.url,
                screenNumber: moveToScreen,
                placement: placement
            )
            return "Opened tab \"\(match.title.prefix(60))\" in a new window. \(result)"
        }

        let isSafari = ComputerActionExecutor.normalizeApplicationName(match.browserName).contains("safari")
        let escapedBrowser = appleScriptEscaped(match.browserName)
        let script: String
        if isSafari {
            script = """
            tell application "\(escapedBrowser)"
                set w to window \(match.windowIndex)
                set current tab of w to tab \(match.tabIndex) of w
                set index of w to 1
                activate
            end tell
            """
        } else {
            script = """
            tell application "\(escapedBrowser)"
                set w to window \(match.windowIndex)
                set active tab index of w to \(match.tabIndex)
                set index of w to 1
                activate
            end tell
            """
        }
        _ = try runAppleScript(script)

        var summary = "Switched \(match.browserName) (window \(match.windowIndex), tab \(match.tabIndex)) to \"\(match.title.prefix(70))\"."
        if let moveToScreen {
            let moveSummary = try await moveWindow(
                applicationName: match.browserName,
                titleFragment: match.title.isEmpty ? nil : String(match.title.prefix(40)),
                toScreenNumber: moveToScreen,
                placement: placement
            )
            summary += " \(moveSummary)"
        }
        return summary
    }

    private static func appleScriptEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func shellQuoted(_ unquotedText: String) -> String {
        "'" + unquotedText.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
