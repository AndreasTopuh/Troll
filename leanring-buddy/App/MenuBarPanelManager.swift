//
//  MenuBarPanelManager.swift
//  leanring-buddy
//
//  Manages the NSStatusItem (menu bar icon) and a custom borderless NSPanel
//  that drops down below it when clicked. The panel hosts a SwiftUI view
//  (CompanionPanelView) via NSHostingView. Uses the same NSPanel pattern as
//  FloatingSessionButton and GlobalPushToTalkOverlay for consistency.
//
//  The panel is non-activating so it does not steal focus from the user's
//  current app, and auto-dismisses when the user clicks outside.
//

import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    static let trollDismissPanel = Notification.Name("trollDismissPanel")
}

/// Custom NSPanel subclass that can become the key window even with
/// .nonactivatingPanel style, allowing text fields to receive focus.
private class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class MenuBarPanelManager: NSObject {
    private var statusItem: NSStatusItem?
    private var panel: NSPanel?
    private var clickOutsideMonitor: Any?
    private var dismissPanelObserver: NSObjectProtocol?

    private let companionManager: CompanionManager
    private let panelWidth: CGFloat = 340
    private let panelHeight: CGFloat = 380

    init(companionManager: CompanionManager) {
        self.companionManager = companionManager
        super.init()
        createStatusItem()

        dismissPanelObserver = NotificationCenter.default.addObserver(
            forName: .trollDismissPanel,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.hidePanel()
            }
        }
    }

    deinit {
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let observer = dismissPanelObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Status Item

    private func createStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        guard let button = statusItem?.button else { return }

        button.image = makeTrollLogoMenuBarIcon(showsCameraDot: false)
        button.image?.isTemplate = true
        button.action = #selector(statusItemClicked)
        button.target = self

        // A dot on the icon while Troll Care's camera watches — the same moment
        // macOS shows its green camera light, so the two always agree.
        cameraWatchingCancellable = TrollWellbeingMonitor.shared.$isCameraWatching
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isCameraWatching in
                guard let statusButton = self?.statusItem?.button else { return }
                statusButton.image = self?.makeTrollLogoMenuBarIcon(showsCameraDot: isCameraWatching)
                statusButton.image?.isTemplate = true
                statusButton.toolTip = isCameraWatching
                    ? "Troll — camera on, watching for tiredness (numbers only, on this Mac)"
                    : "Troll"
            }
    }

    private var cameraWatchingCancellable: AnyCancellable?

    /// The logo mark (asset TrollLogoMark, the ring with "^ ^" eyes), sized for the menu
    /// bar. Drawn as a template image, so macOS colors it for light and dark
    /// menu bars. Falls back to the old drawn icon if the asset is missing.
    private func makeTrollLogoMenuBarIcon(showsCameraDot: Bool) -> NSImage {
        guard let logoMarkImage = NSImage(named: "TrollLogoMark") else { return makeQuotationMarkMenuBarIcon() }
        let iconSize: CGFloat = 18
        return NSImage(size: NSSize(width: iconSize, height: iconSize), flipped: false) { iconRect in
            logoMarkImage.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1)
            if showsCameraDot {
                // Small filled dot, bottom-right: "Troll is watching". A clear
                // ring around it keeps it apart from the logo's circle.
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: NSRect(x: iconSize - 7.5, y: -1.5, width: 9, height: 9)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: iconSize - 6, y: 0, width: 6, height: 6)).fill()
            }
            return true
        }
    }

    /// Draws geometric double quotation marks (`” ”`) — the previous menu bar icon, kept as the fallback.
    private func makeQuotationMarkMenuBarIcon() -> NSImage {
        let iconSize: CGFloat = 18
        let image = NSImage(size: NSSize(width: iconSize, height: iconSize), flipped: false) { _ in
            NSColor.black.setFill()

            func drawQuoteGlyph(headCenterX cx: CGFloat) {
                let headRadius: CGFloat = 2.35
                let headCenterY: CGFloat = 11.4
                let headRect = NSRect(
                    x: cx - headRadius,
                    y: headCenterY - headRadius,
                    width: headRadius * 2,
                    height: headRadius * 2
                )
                NSBezierPath(ovalIn: headRect).fill()

                let tail = NSBezierPath()
                tail.move(to: CGPoint(x: cx + headRadius - 0.1, y: headCenterY))
                tail.curve(
                    to: CGPoint(x: cx - 2.1, y: 4.3),
                    controlPoint1: CGPoint(x: cx + headRadius + 0.1, y: 7.8),
                    controlPoint2: CGPoint(x: cx + 0.1, y: 5.4)
                )
                tail.line(to: CGPoint(x: cx - 2.75, y: 5.15))
                tail.curve(
                    to: CGPoint(x: cx + 0.25, y: headCenterY - headRadius + 0.3),
                    controlPoint1: CGPoint(x: cx - 0.65, y: 6.4),
                    controlPoint2: CGPoint(x: cx + 0.45, y: 7.7)
                )
                tail.close()
                tail.fill()
            }

            drawQuoteGlyph(headCenterX: 5.8)
            drawQuoteGlyph(headCenterX: 12.6)
            return true
        }
        return image
    }

    /// Opens the panel automatically on app launch so the user sees
    /// permissions and the start button right away.
    func showPanelOnLaunch() {
        // Small delay so the status item has time to appear in the menu bar
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.showPanel()
        }
    }

    @objc private func statusItemClicked() {
        if let panel, panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    // MARK: - Panel Lifecycle

    private func showPanel() {
        if panel == nil {
            createPanel()
        }

        positionPanelBelowStatusItem()

        panel?.makeKeyAndOrderFront(nil)
        panel?.orderFrontRegardless()
        installClickOutsideMonitor()
    }

    private func hidePanel() {
        panel?.orderOut(nil)
        removeClickOutsideMonitor()
    }

    private func createPanel() {
        let companionPanelView = CompanionPanelView(companionManager: companionManager)
            .frame(width: panelWidth)

        let hostingView = NSHostingView(rootView: companionPanelView)
        hostingView.frame = NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = .clear

        let menuBarPanel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        menuBarPanel.isFloatingPanel = true
        menuBarPanel.level = .floating
        menuBarPanel.isOpaque = false
        menuBarPanel.backgroundColor = .clear
        menuBarPanel.hasShadow = false
        menuBarPanel.hidesOnDeactivate = false
        menuBarPanel.isExcludedFromWindowsMenu = true
        menuBarPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        menuBarPanel.isMovableByWindowBackground = false
        menuBarPanel.titleVisibility = .hidden
        menuBarPanel.titlebarAppearsTransparent = true

        menuBarPanel.contentView = hostingView
        panel = menuBarPanel
    }

    private func positionPanelBelowStatusItem() {
        guard let panel else { return }
        guard let buttonWindow = statusItem?.button?.window else { return }

        let statusItemFrame = buttonWindow.frame
        let gapBelowMenuBar: CGFloat = 4

        // Calculate the panel's content height from the hosting view's fitting size
        // so the panel snugly wraps the SwiftUI content instead of using a fixed height.
        let fittingSize = panel.contentView?.fittingSize ?? CGSize(width: panelWidth, height: panelHeight)
        let actualPanelHeight = fittingSize.height

        // Horizontally center the panel beneath the status item icon
        let panelOriginX = statusItemFrame.midX - (panelWidth / 2)
        let panelOriginY = statusItemFrame.minY - actualPanelHeight - gapBelowMenuBar

        panel.setFrame(
            NSRect(x: panelOriginX, y: panelOriginY, width: panelWidth, height: actualPanelHeight),
            display: true
        )
    }

    // MARK: - Click Outside Dismissal

    /// Installs a global event monitor that hides the panel when the user clicks
    /// anywhere outside it — the same transient dismissal behavior as NSPopover.
    /// Uses a short delay so that system permission dialogs (triggered by Grant
    /// buttons in the panel) don't immediately dismiss the panel when they appear.
    private func installClickOutsideMonitor() {
        removeClickOutsideMonitor()

        clickOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self, let panel = self.panel else { return }

            // Check if the click is inside the status item button — if so, the
            // statusItemClicked handler will toggle the panel, so don't also hide.
            let clickLocation = NSEvent.mouseLocation
            if panel.frame.contains(clickLocation) {
                return
            }

            // Delay dismissal slightly to avoid closing the panel when
            // a system permission dialog appears (e.g. microphone access).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard panel.isVisible else { return }

                // If permissions aren't all granted yet, a system dialog
                // may have focus — don't dismiss during onboarding.
                if !self.companionManager.allPermissionsGranted && !NSApp.isActive {
                    return
                }

                self.hidePanel()
            }
        }
    }

    private func removeClickOutsideMonitor() {
        if let monitor = clickOutsideMonitor {
            NSEvent.removeMonitor(monitor)
            clickOutsideMonitor = nil
        }
    }
}
