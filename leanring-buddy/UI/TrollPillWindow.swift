//
//  TrollPillWindow.swift
//  leanring-buddy
//
//  Troll's on-screen presence: a small glass "island" attached to the top edge of
//  the screen, directly under the camera notch (like the iPhone Dynamic
//  Island / macOS notch apps). It drops down from the notch when Troll wakes
//  up and tucks back in when Troll goes to sleep.
//
//  This file is the window; how the island looks is UI/TrollPillContentView.swift.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class TrollPillWindowController {
    private let islandPanel: NSPanel
    private var modeCancellable: AnyCancellable?
    private var pendingHideWorkItem: DispatchWorkItem?
    private var isIslandOnScreen = false

    /// The panel is wide enough for the expanded island; the transparent
    /// area around the island lets clicks through.
    private static let panelWidth: CGFloat = 360
    /// Height of the visible content row below the notch.
    static let contentRowHeight = TrollIslandContentView.contentRowHeight

    init(companionManager: CompanionManager) {
        islandPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: Self.panelWidth, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        islandPanel.isOpaque = false
        islandPanel.backgroundColor = .clear
        islandPanel.hasShadow = false
        // Above the menu bar so the island can sit flush under the notch;
        // non-activating so Troll's typing/clicking keeps going to the user's app.
        islandPanel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 2)
        islandPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        islandPanel.hidesOnDeactivate = false
        islandPanel.contentView = NSHostingView(rootView: TrollIslandView(companionManager: companionManager))

        modeCancellable = companionManager.$trollPillMode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newPillMode in
                self?.updateVisibility(for: newPillMode)
            }
    }

    private func updateVisibility(for pillMode: TrollPillMode) {
        if pillMode == .hidden {
            // Short grace period so the island doesn't flicker between turns.
            pendingHideWorkItem?.cancel()
            let hideWorkItem = DispatchWorkItem { [weak self] in self?.tuckIntoNotch() }
            pendingHideWorkItem = hideWorkItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: hideWorkItem)
        } else {
            pendingHideWorkItem?.cancel()
            pendingHideWorkItem = nil
            dropDownFromNotch()
        }
    }

    /// The built-in display (it has the camera); otherwise the main screen.
    private func screenWithCamera() -> NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
    }

    /// Notch height on notched displays, menu bar height elsewhere.
    static func topInset(of screen: NSScreen) -> CGFloat {
        screen.safeAreaInsets.top > 0 ? screen.safeAreaInsets.top : (screen.frame.maxY - screen.visibleFrame.maxY)
    }

    private func islandFrame(on screen: NSScreen) -> NSRect {
        let islandHeight = Self.topInset(of: screen) + Self.contentRowHeight
        return NSRect(
            x: screen.frame.midX - Self.panelWidth / 2,
            y: screen.frame.maxY - islandHeight,
            width: Self.panelWidth,
            height: islandHeight
        )
    }

    private func dropDownFromNotch() {
        guard !isIslandOnScreen, let targetScreen = screenWithCamera() else { return }
        isIslandOnScreen = true
        let finalFrame = islandFrame(on: targetScreen)
        var startFrame = finalFrame
        startFrame.origin.y += Self.contentRowHeight // hidden behind the top edge
        islandPanel.setFrame(startFrame, display: false)
        islandPanel.alphaValue = 0
        islandPanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { animationContext in
            animationContext.duration = 0.32
            animationContext.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1.0) // springy ease-out
            islandPanel.animator().setFrame(finalFrame, display: true)
            islandPanel.animator().alphaValue = 1
        }
    }

    private func tuckIntoNotch() {
        guard isIslandOnScreen else { return }
        isIslandOnScreen = false
        var endFrame = islandPanel.frame
        endFrame.origin.y += Self.contentRowHeight
        NSAnimationContext.runAnimationGroup({ animationContext in
            animationContext.duration = 0.22
            animationContext.timingFunction = CAMediaTimingFunction(name: .easeIn)
            islandPanel.animator().setFrame(endFrame, display: true)
            islandPanel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isIslandOnScreen else { return }
                self.islandPanel.orderOut(nil)
            }
        })
    }
}

// MARK: - SwiftUI

/// Connects the island's look to Troll's state.
private struct TrollIslandView: View {
    @ObservedObject var companionManager: CompanionManager
    /// The eye shows whenever Troll Care's camera is watching.
    @ObservedObject private var wellbeingMonitor = TrollWellbeingMonitor.shared

    var body: some View {
        TrollIslandContentView(
            pillMode: companionManager.trollPillMode,
            audioLevel: companionManager.currentAudioPowerLevel,
            isCameraWatching: wellbeingMonitor.isCameraWatching,
            onCancel: { companionManager.cancelEverythingFromPill() },
            onConfirm: { companionManager.confirmFromPill() },
            onOpenTrollCare: { TrollCareWindowController.shared.show() }
        )
    }
}
