//
//  TrollEdgeBarWindow.swift
//  leanring-buddy
//
//  The window of Troll Care's side bar: a transparent, non-activating panel
//  glued to the right edge of the main screen. Clicks pass through wherever
//  nothing is drawn. How it looks is UI/TrollEdgeBarView.swift.
//

import AppKit
import Combine
import SwiftUI

/// What the side bar shows — filled by TrollWellbeingMonitor on every check.
@MainActor
final class TrollEdgeBarModel: ObservableObject {
    @Published var isVisible = false
    @Published var keyPoints: [TrollKeyPoint] = []
    @Published var careStateTitle = TrollCareState.notWatching.title
    @Published var careStateIconName = TrollCareState.notWatching.systemIconName
    @Published var nextBreakReminderDate: Date?
    @Published var isBreakReminderPaused = false
    /// Hidden by the user (a small tab stays). Remembered.
    @Published var isCollapsed = UserDefaults.standard.bool(forKey: TrollEdgeBarModel.collapsedDefaultsKey) {
        didSet { UserDefaults.standard.set(isCollapsed, forKey: Self.collapsedDefaultsKey) }
    }
    static let collapsedDefaultsKey = "trollCareEdgeBarCollapsed"
}

struct TrollEdgeBarActions {
    var postponeBreak: (Int) -> Void = { _ in }
    var setBreakReminderPaused: (Bool) -> Void = { _ in }
    var openTrollCare: () -> Void = {}
}

@MainActor
final class TrollEdgeBarWindowController {
    private let edgeBarPanel: NSPanel
    private let edgeBarModel: TrollEdgeBarModel
    private var visibilityCancellable: AnyCancellable?
    private var screenChangeObserver: NSObjectProtocol?

    /// Wide enough for the bar and the card next to it.
    private static let panelSize = NSSize(
        width: TrollEdgeBarContentView.barWidth + TrollEdgeBarContentView.cardWidth + 16,
        height: TrollEdgeBarContentView.barHeight(ringCount: 3) + 40
    )
    /// Below the menu bar and the things that live in the top-right corner.
    private static let distanceFromTopOfScreen: CGFloat = 150

    init(edgeBarModel: TrollEdgeBarModel, actions: TrollEdgeBarActions) {
        self.edgeBarModel = edgeBarModel
        edgeBarPanel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        edgeBarPanel.isOpaque = false
        edgeBarPanel.backgroundColor = .clear
        edgeBarPanel.hasShadow = false
        // Above ordinary windows, never taking the keyboard from the user's app.
        edgeBarPanel.level = .floating
        edgeBarPanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        edgeBarPanel.hidesOnDeactivate = false
        edgeBarPanel.contentView = NSHostingView(rootView: TrollEdgeBarHostView(edgeBarModel: edgeBarModel, actions: actions))

        visibilityCancellable = edgeBarModel.$isVisible
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] shouldBeVisible in
                self?.setVisible(shouldBeVisible)
            }
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.placeAtScreenEdge() }
        }
    }

    private func setVisible(_ shouldBeVisible: Bool) {
        if shouldBeVisible {
            placeAtScreenEdge()
            edgeBarPanel.orderFrontRegardless()
        } else {
            edgeBarPanel.orderOut(nil)
        }
    }

    /// The right edge of the screen that has the menu bar.
    private func placeAtScreenEdge() {
        guard let menuBarScreen = NSScreen.screens.first else { return }
        edgeBarPanel.setFrame(
            NSRect(
                x: menuBarScreen.frame.maxX - Self.panelSize.width,
                y: menuBarScreen.frame.maxY - Self.distanceFromTopOfScreen - Self.panelSize.height,
                width: Self.panelSize.width,
                height: Self.panelSize.height
            ),
            display: true
        )
    }
}

/// Connects the side bar's look to its model.
private struct TrollEdgeBarHostView: View {
    @ObservedObject var edgeBarModel: TrollEdgeBarModel
    let actions: TrollEdgeBarActions

    var body: some View {
        TrollEdgeBarContentView(
            keyPoints: edgeBarModel.keyPoints,
            careStateTitle: edgeBarModel.careStateTitle,
            careStateIconName: edgeBarModel.careStateIconName,
            nextBreakReminderDate: edgeBarModel.nextBreakReminderDate,
            isBreakReminderPaused: edgeBarModel.isBreakReminderPaused,
            onPostponeBreak: actions.postponeBreak,
            onSetBreakReminderPaused: actions.setBreakReminderPaused,
            onOpenTrollCare: actions.openTrollCare,
            isCollapsed: edgeBarModel.isCollapsed,
            onSetCollapsed: { edgeBarModel.isCollapsed = $0 }
        )
    }
}
