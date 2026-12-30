//
//  TrollBackgroundPointer.swift
//  leanring-buddy
//
//  Troll's own mouse. A click or scroll is delivered straight to the app
//  that owns the window under the target point, so the user's real cursor
//  never moves and (where the app allows it) the user's frontmost app keeps
//  the keyboard. On screen the user sees Troll's cursor icon glide and click
//  (TrollControlOverlay) while their own mouse stays where it is.
//
//  How (measured 2026-11-15 on this Mac, macOS 27):
//  - An event posted to a process (CGEvent.postToPid) reaches the app without
//    going through the window server, so it moves no cursor. But it also
//    arrives without the two things the window server normally adds, and
//    AppKit then drops it: the window number (event fields 51, 91, 92) and
//    the position inside that window (private CGEventSetWindowLocation).
//    With both filled in, AppKit routes it exactly like a real click.
//  - Proven: AppKit button, plain view, double click, right click and scroll
//    in a background test app; click and scroll in Google Chrome while VS
//    Code stayed frontmost — user cursor moved 0 px every time.
//  - A view that refuses "first mouse" (WebKit pages, for example) ignores a
//    click while its app is in the background, exactly as it ignores a real
//    first click. For apps not known to click through, Troll activates the
//    app first (a real click would do that too) and then posts the click —
//    still without touching the cursor.
//  - Menus, the Dock, the menu bar and anything else that is not a normal
//    app window keep using the old system click (cursor borrowed and restored).
//

import AppKit
import CoreGraphics

nonisolated enum TrollBackgroundPointer {
    struct OnScreenWindow: Equatable {
        let processIdentifier: pid_t
        let windowNumber: Int
        /// CoreGraphics global coordinates (top-left origin of the primary display).
        let bounds: CGRect
        /// 0 = a normal app window; menus, the Dock, overlays are higher.
        let layer: Int
        /// False for system helpers such as WindowManager, whose layer-0
        /// windows are the Stage Manager thumbnails lying over real apps.
        var isOwnedByRegularApplication = true
    }

    enum Delivery: Equatable {
        /// Post to the app as it is: nothing on the user's side changes.
        case postedToApplication
        /// Bring the app forward first (its views ignore background clicks), then post.
        case activateApplicationThenPost
        /// The old way: a system-wide event at the cursor position.
        case systemEvent
    }

    /// Off switch: `defaults write <bundle id> trollBackgroundClicksEnabled -bool false`.
    static let isEnabledDefaultsKey = "trollBackgroundClicksEnabled"
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: isEnabledDefaultsKey) as? Bool ?? true
    }

    /// Apps whose content takes a click while the app is in the background.
    /// Chrome is measured; the others share its engine (Chromium).
    static let applicationsAcceptingBackgroundClicks: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.canary", "org.chromium.Chromium",
        "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser"
    ]

    // MARK: Pure decisions

    /// The window a click at `eventLocation` would land in: the frontmost one
    /// containing the point. Troll's own windows and full-screen overlays of
    /// other apps (transparent, click-through) are looked through. Returns nil
    /// when the point is on something that is not a normal window (a menu,
    /// the Dock, the menu bar, the desktop).
    static func targetWindow(
        at eventLocation: CGPoint,
        amongWindowsFrontToBack windowsFrontToBack: [OnScreenWindow],
        ownProcessIdentifier: pid_t,
        displayBounds: [CGRect]
    ) -> OnScreenWindow? {
        for window in windowsFrontToBack where window.bounds.contains(eventLocation) {
            if window.processIdentifier == ownProcessIdentifier { continue }
            // A Stage Manager thumbnail (or another system helper's window) is
            // not something to post a click into: the system click handles it.
            if window.layer == 0 { return window.isOwnedByRegularApplication ? window : nil }
            let coversAWholeDisplay = displayBounds.contains { displayFrame in
                window.bounds.width >= displayFrame.width - 1 && window.bounds.height >= displayFrame.height - 1
            }
            if coversAWholeDisplay { continue }
            return nil
        }
        return nil
    }

    static func delivery(
        isBackgroundPostingAvailable: Bool,
        targetWindow: OnScreenWindow?,
        isTargetApplicationActive: Bool,
        targetBundleIdentifier: String?
    ) -> Delivery {
        guard isBackgroundPostingAvailable, targetWindow != nil else { return .systemEvent }
        if isTargetApplicationActive { return .postedToApplication }
        if let targetBundleIdentifier, applicationsAcceptingBackgroundClicks.contains(targetBundleIdentifier) {
            return .postedToApplication
        }
        return .activateApplicationThenPost
    }

    /// The click's position inside its window (top-left origin), which the
    /// window server would normally fill in.
    static func locationInsideWindow(ofEventLocation eventLocation: CGPoint, windowBounds: CGRect) -> CGPoint {
        CGPoint(x: eventLocation.x - windowBounds.minX, y: eventLocation.y - windowBounds.minY)
    }

    // MARK: System access

    private typealias SetWindowLocationFunction = @convention(c) (CGEvent, CGPoint) -> Void

    /// Private CoreGraphics call, looked up by name at run time: on a macOS
    /// without it this is nil and Troll simply keeps using system clicks.
    private static let setEventWindowLocation: SetWindowLocationFunction? = {
        guard let functionPointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else { return nil }
        return unsafeBitCast(functionPointer, to: SetWindowLocationFunction.self)
    }()

    static var isBackgroundPostingAvailable: Bool { isEnabled && setEventWindowLocation != nil }

    static func onScreenWindowsFrontToBack() -> [OnScreenWindow] {
        guard let windowInfoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return windowInfoList.compactMap { windowInfo in
            guard let processIdentifier = windowInfo[kCGWindowOwnerPID as String] as? pid_t,
                  let windowNumber = windowInfo[kCGWindowNumber as String] as? Int,
                  let boundsDictionary = windowInfo[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary as CFDictionary) else { return nil }
            return OnScreenWindow(
                processIdentifier: processIdentifier,
                windowNumber: windowNumber,
                bounds: bounds,
                layer: windowInfo[kCGWindowLayer as String] as? Int ?? 0,
                isOwnedByRegularApplication: NSRunningApplication(processIdentifier: processIdentifier)?.activationPolicy == .regular
            )
        }
    }

    static func displayBoundsInEventCoordinates() -> [CGRect] {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        var displayIdentifiers = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displayIdentifiers, &displayCount)
        return displayIdentifiers.map { CGDisplayBounds($0) }
    }

    /// Fills in what the window server would have added and posts the event
    /// to the window's app. The user's cursor is not involved.
    static func post(_ pointerEvent: CGEvent, to window: OnScreenWindow, at eventLocation: CGPoint) {
        guard let setEventWindowLocation else { return }
        // Same marker as Troll's other synthetic events (see ComputerActionExecutor).
        pointerEvent.setIntegerValueField(.eventSourceUserData, value: ComputerActionExecutor.syntheticEventMarker)
        for windowNumberFieldRawValue in [UInt32(51), 91, 92] {
            if let windowNumberField = CGEventField(rawValue: windowNumberFieldRawValue) {
                pointerEvent.setIntegerValueField(windowNumberField, value: Int64(window.windowNumber))
            }
        }
        setEventWindowLocation(pointerEvent, locationInsideWindow(ofEventLocation: eventLocation, windowBounds: window.bounds))
        pointerEvent.postToPid(window.processIdentifier)
    }

    /// Works out where and how an action at `eventLocation` must be delivered,
    /// activating the target app first when that is the only way it will take
    /// the click. Returns nil when the old system event has to be used.
    @MainActor
    static func prepareTarget(at eventLocation: CGPoint, actionName: String, mayActivateApplication: Bool = true) async -> OnScreenWindow? {
        let ownProcessIdentifier = ProcessInfo.processInfo.processIdentifier
        guard let targetWindow = targetWindow(
            at: eventLocation,
            amongWindowsFrontToBack: onScreenWindowsFrontToBack(),
            ownProcessIdentifier: ownProcessIdentifier,
            displayBounds: displayBoundsInEventCoordinates()
        ) else {
            if isBackgroundPostingAvailable { print("🖱️ \(actionName): not on a normal app window — using a system event (cursor borrowed for an instant)") }
            return nil
        }
        let targetApplication = NSRunningApplication(processIdentifier: targetWindow.processIdentifier)
        let targetApplicationName = targetApplication?.localizedName ?? "pid \(targetWindow.processIdentifier)"
        switch delivery(
            isBackgroundPostingAvailable: isBackgroundPostingAvailable,
            targetWindow: targetWindow,
            isTargetApplicationActive: targetApplication?.isActive ?? false,
            targetBundleIdentifier: targetApplication?.bundleIdentifier
        ) {
        case .systemEvent:
            return nil
        case .postedToApplication:
            print("🖱️ \(actionName) → \(targetApplicationName) with Troll's own mouse (your cursor and frontmost app untouched)")
            return targetWindow
        case .activateApplicationThenPost where !mayActivateApplication:
            // Scrolling reaches a background window without bringing its app forward (as it does for a real mouse).
            print("🖱️ \(actionName) → \(targetApplicationName) with Troll's own mouse (your cursor and frontmost app untouched)")
            return targetWindow
        case .activateApplicationThenPost:
            // Opening the app through the workspace brings it forward reliably;
            // a plain activate() from a background app is often refused by macOS.
            if let applicationBundleURL = targetApplication?.bundleURL {
                let openConfiguration = NSWorkspace.OpenConfiguration()
                openConfiguration.activates = true
                _ = try? await NSWorkspace.shared.openApplication(at: applicationBundleURL, configuration: openConfiguration)
            } else {
                targetApplication?.activate()
            }
            let activationDeadline = Date().addingTimeInterval(0.7)
            while targetApplication?.isActive != true, Date() < activationDeadline, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
            print("🖱️ \(actionName) → \(targetApplicationName) with Troll's own mouse (app brought forward first; your cursor untouched)")
            return targetWindow
        }
    }

    /// Returns true when the click was delivered without the user's cursor.
    @MainActor
    static func click(at clickLocation: CGPoint, clickCount: Int, isRightClick: Bool, beforeButtons: (() -> Void)?) async -> Bool {
        guard let targetWindow = await prepareTarget(at: clickLocation, actionName: isRightClick ? "Right click" : (clickCount > 1 ? "Double click" : "Click")) else { return false }
        beforeButtons?()
        let mouseButton: CGMouseButton = isRightClick ? .right : .left
        let mouseDownType: CGEventType = isRightClick ? .rightMouseDown : .leftMouseDown
        let mouseUpType: CGEventType = isRightClick ? .rightMouseUp : .leftMouseUp
        for clickNumber in 1...max(1, clickCount) {
            for mouseEventType in [mouseDownType, mouseUpType] {
                guard let mouseEvent = CGEvent(mouseEventSource: nil, mouseType: mouseEventType, mouseCursorPosition: clickLocation, mouseButton: mouseButton) else { continue }
                // Click state tells apps this is the 2nd click of a double-click.
                mouseEvent.setIntegerValueField(.mouseEventClickState, value: Int64(clickNumber))
                post(mouseEvent, to: targetWindow, at: clickLocation)
                try? await Task.sleep(nanoseconds: 40_000_000)
            }
        }
        return true
    }

    /// Returns true when the scroll was delivered without the user's cursor.
    @MainActor
    static func scroll(at scrollLocation: CGPoint, lines scrollLines: Int) async -> Bool {
        guard let targetWindow = await prepareTarget(at: scrollLocation, actionName: "Scroll", mayActivateApplication: false) else { return false }
        guard let scrollEvent = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(scrollLines), wheel2: 0, wheel3: 0) else { return false }
        scrollEvent.location = scrollLocation
        post(scrollEvent, to: targetWindow, at: scrollLocation)
        return true
    }
}
