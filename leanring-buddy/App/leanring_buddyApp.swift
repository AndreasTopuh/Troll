//
//  leanring_buddyApp.swift
//  leanring-buddy
//
//  Companion app with a status item in the macOS menu bar (clicking it opens
//  a floating panel with the voice controls) and, since 2026-11-18, a Dock
//  icon like the user's Pulse app (LSUIElement=false). Clicking the Dock
//  icon opens the Troll Care window. No main window.
//

import ServiceManagement
import SwiftUI

@main
struct leanring_buddyApp: App {
    @NSApplicationDelegateAdaptor(CompanionAppDelegate.self) var appDelegate

    var body: some Scene {
        // The app lives in the menu bar panel managed by the AppDelegate and
        // the Troll Care window. This empty Settings scene satisfies SwiftUI's
        // requirement for at least one scene.
        Settings {
            EmptyView()
        }
    }
}

/// Manages the companion lifecycle: creates the menu bar panel and starts
/// the companion voice pipeline on launch.
@MainActor
final class CompanionAppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarPanelManager: MenuBarPanelManager?
    private let companionManager = CompanionManager()

    func applicationDidFinishLaunching(_ notification: Notification) {
        FlowLogFileMirror.start()
        print("🎯 Troll: Starting...")
        print("🎯 Troll: Version \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")")

        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 0])

        menuBarPanelManager = MenuBarPanelManager(companionManager: companionManager)
        companionManager.start()
        // "Hey Siri, ask Troll …" — requests that arrived while Troll was
        // starting (Siri launched it) run now.
        TrollSiriInbox.shared.connect { [companionManager] siriRequest in
            companionManager.handleRequestFromSiri(siriRequest)
        }
        // Auto-open the panel if the user still needs to do something:
        // either they haven't onboarded yet, or permissions were revoked.
        if !companionManager.hasCompletedOnboarding || !companionManager.allPermissionsGranted {
            menuBarPanelManager?.showPanelOnLaunch()
        }
        registerAsLoginItemIfNeeded()
    }

    /// A click on Troll's Dock icon opens the Troll Care window (the only
    /// window Troll has besides the menu-bar panel).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        TrollCareWindowController.shared.show()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        companionManager.stop()
    }

    /// Registers the app as a login item so it launches automatically on
    /// startup. Uses SMAppService which shows the app in System Settings >
    /// General > Login Items, letting the user toggle it off if they want.
    ///
    /// Troll is used daily from /Applications/Troll.app (installed with
    /// scripts/dev/install_troll.sh, like Pulse). Only that copy registers:
    /// a run from Xcode's DerivedData must not take the login item over —
    /// before 2026-11-18 it pointed at the Debug build, and Siri could not
    /// launch that copy (permErr -54). When the /Applications copy finds the
    /// login item registered for another path, it registers again for itself.
    private func registerAsLoginItemIfNeeded() {
        let currentAppPath = Bundle.main.bundleURL.path
        guard currentAppPath.hasPrefix("/Applications/") else {
            print("🎯 Troll: login item left alone — running from \(currentAppPath), not /Applications")
            return
        }
        let loginItemService = SMAppService.mainApp
        let loginItemPathDefaultsKey = "trollLoginItemRegisteredAppPath"
        let registeredAppPath = UserDefaults.standard.string(forKey: loginItemPathDefaultsKey)
        if loginItemService.status == .enabled && registeredAppPath != currentAppPath {
            try? loginItemService.unregister()
        }
        if loginItemService.status != .enabled {
            UserDefaults.standard.set(currentAppPath, forKey: loginItemPathDefaultsKey)
            do {
                try loginItemService.register()
                print("🎯 Troll: Registered as login item")
            } catch {
                print("⚠️ Troll: Failed to register as login item: \(error)")
            }
        }
    }
}
