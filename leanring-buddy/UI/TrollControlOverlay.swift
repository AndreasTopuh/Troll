//
//  TrollControlOverlay.swift
//  leanring-buddy
//
//  Shows clearly when Troll is in control of the Mac, the way browser agents
//  (Claude for Chrome, OpenAI Operator) do it:
//    - a soft glowing border around the screen while Troll works,
//    - a small "Troll" tag riding next to the mouse pointer,
//    - a ripple wherever Troll clicks.
//  Everything here ignores the mouse, so it never blocks clicks.
//

import AppKit
import Combine
import SwiftUI

@MainActor
final class TrollControlOverlay: ObservableObject {
    /// Click ripples in global CoreGraphics coordinates (top-left origin of primary display).
    @Published fileprivate var activeClickRipples: [ClickRipple] = []
    /// One virtual cursor per running task (completely separate from the
    /// user's physical mouse cursor). Each has its own color and a label with
    /// the task it belongs to, and stays where that task last acted — so
    /// several tasks working at once are several cursors on the screens.
    @Published fileprivate var agentPointers: [AgentPointer] = []

    private var overlayPanels: [(panel: NSPanel, screenFrame: CGRect)] = []

    fileprivate struct ClickRipple: Identifiable {
        let id = UUID()
        let eventLocation: CGPoint
        let colorIndex: Int
    }

    struct AgentPointer: Identifiable, Equatable {
        /// The task's call ID ("default" when the caller has no task).
        let id: String
        var label: String
        /// Index into the cursor color palette; stable for the task's lifetime.
        let colorIndex: Int
        /// Global CoreGraphics coordinates (top-left origin of the primary display).
        var eventLocation: CGPoint
    }

    nonisolated static let defaultPointerTaskID = "default"
    nonisolated static let pointerColorCount = 5

    var isShowing: Bool { !overlayPanels.isEmpty }
    /// Where the most recently moved cursor is.
    var currentAgentPointerEventLocation: CGPoint? { agentPointers.last?.eventLocation }
    var visibleAgentPointers: [AgentPointer] { agentPointers }

    /// The lowest palette color no visible cursor is using, so two tasks
    /// never share a color while fewer tasks than colors are running.
    nonisolated static func colorIndexForNewPointer(colorIndexesInUse: [Int], paletteColorCount: Int = pointerColorCount) -> Int {
        for candidateColorIndex in 0..<paletteColorCount where !colorIndexesInUse.contains(candidateColorIndex) {
            return candidateColorIndex
        }
        return colorIndexesInUse.count % max(paletteColorCount, 1)
    }

    /// "Troll · move Chrome to screen" — the first words of the task, short
    /// enough to sit next to a cursor.
    nonisolated static func pointerLabel(forTaskDescription taskDescription: String?, maximumCharacters: Int = 26) -> String {
        guard let taskDescription else { return "Troll" }
        let taskWords = taskDescription
            .replacingOccurrences(of: "\n", with: " ")
            .split(separator: " ")
        guard !taskWords.isEmpty else { return "Troll" }
        var shortTaskText = ""
        for taskWord in taskWords {
            let candidateText = shortTaskText.isEmpty ? String(taskWord) : shortTaskText + " " + taskWord
            if candidateText.count > maximumCharacters { break }
            shortTaskText = candidateText
        }
        if shortTaskText.isEmpty { shortTaskText = String(taskWords[0].prefix(maximumCharacters)) }
        let wasShortened = shortTaskText.count < taskDescription.trimmingCharacters(in: .whitespacesAndNewlines).count
        return "Troll · \(shortTaskText)\(wasShortened ? "…" : "")"
    }

    /// Shows the control border + Troll's independent multi-mouse virtual cursor overlay across all displays.
    func show() {
        guard overlayPanels.isEmpty else { return }
        for targetScreen in NSScreen.screens {
            let newOverlayPanel = NSPanel(
                contentRect: targetScreen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            newOverlayPanel.isOpaque = false
            newOverlayPanel.backgroundColor = .clear
            newOverlayPanel.hasShadow = false
            newOverlayPanel.ignoresMouseEvents = true
            newOverlayPanel.level = .screenSaver
            newOverlayPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            newOverlayPanel.contentView = NSHostingView(
                rootView: TrollControlOverlayView(controlOverlay: self, screenFrame: targetScreen.frame)
            )
            newOverlayPanel.setFrame(targetScreen.frame, display: true)
            newOverlayPanel.alphaValue = 0
            newOverlayPanel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { animationContext in
                animationContext.duration = 0.25
                newOverlayPanel.animator().alphaValue = 1
            }
            overlayPanels.append((panel: newOverlayPanel, screenFrame: targetScreen.frame))
        }
    }

    func hide() {
        agentPointers.removeAll()
        activeClickRipples.removeAll()
        guard !overlayPanels.isEmpty else { return }
        let closingPanels = overlayPanels
        overlayPanels.removeAll()
        NSAnimationContext.runAnimationGroup({ animationContext in
            animationContext.duration = 0.25
            for entry in closingPanels {
                entry.panel.animator().alphaValue = 0
            }
        }, completionHandler: {
            for entry in closingPanels {
                entry.panel.orderOut(nil)
            }
        })
    }

    /// Moves the cursor of one task (in global CoreGraphics coordinates),
    /// creating it with its own color the first time that task moves.
    func updateAgentPointer(
        taskID: String = TrollControlOverlay.defaultPointerTaskID,
        taskDescription: String? = nil,
        atEventLocation eventLocation: CGPoint
    ) {
        if overlayPanels.isEmpty { show() }
        if let existingPointerIndex = agentPointers.firstIndex(where: { $0.id == taskID }) {
            // Move it to the end too: the last cursor is drawn on top.
            var movedPointer = agentPointers.remove(at: existingPointerIndex)
            movedPointer.eventLocation = eventLocation
            agentPointers.append(movedPointer)
        } else {
            agentPointers.append(AgentPointer(
                id: taskID,
                label: Self.pointerLabel(forTaskDescription: taskDescription),
                colorIndex: Self.colorIndexForNewPointer(colorIndexesInUse: agentPointers.map(\.colorIndex)),
                eventLocation: eventLocation
            ))
        }
    }

    /// Removes one task's cursor when that task ends or is cancelled; the
    /// cursors of tasks still running stay.
    func removeAgentPointer(taskID: String) {
        agentPointers.removeAll { $0.id == taskID }
    }

    /// `clickLocationInEventSpace` uses CoreGraphics global coordinates
    /// (top-left origin of the primary display), like mouse events.
    func showClickRipple(
        taskID: String = TrollControlOverlay.defaultPointerTaskID,
        taskDescription: String? = nil,
        atEventLocation clickLocationInEventSpace: CGPoint
    ) {
        updateAgentPointer(taskID: taskID, taskDescription: taskDescription, atEventLocation: clickLocationInEventSpace)
        let clickRipple = ClickRipple(
            eventLocation: clickLocationInEventSpace,
            colorIndex: agentPointers.first(where: { $0.id == taskID })?.colorIndex ?? 0
        )
        activeClickRipples.append(clickRipple)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.activeClickRipples.removeAll { $0.id == clickRipple.id }
        }
    }

    /// Maps a CoreGraphics global point (top-left origin of primary screen) into a specific
    /// display overlay's SwiftUI top-left coordinates, or `nil` if the point lies on another screen.
    nonisolated static func overlayLocalPoint(
        forEventLocation eventLocation: CGPoint,
        screenFrame: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGPoint? {
        let appKitPoint = CGPoint(x: eventLocation.x, y: primaryScreenHeight - eventLocation.y)
        guard screenFrame.insetBy(dx: -1, dy: -1).contains(appKitPoint) else { return nil }
        return CGPoint(
            x: appKitPoint.x - screenFrame.minX,
            y: screenFrame.maxY - appKitPoint.y
        )
    }
}

/// Troll's colour while it works on the screen: greys only (the user,
/// 2026-11-16) — a dark grey arrow with a white outline, like the system
/// cursor, readable on light and dark screens.
private let trollAccentColor = Color(red: 0.282, green: 0.282, blue: 0.290)   // #48484A

/// One grey per running task (white label text stays ≥ 6 : 1). The first is
/// Troll's own, so a single task looks exactly as before.
private let trollPointerColors: [Color] = [
    trollAccentColor,
    Color(red: 0.388, green: 0.388, blue: 0.400),   // #636366
    Color(red: 0.173, green: 0.173, blue: 0.180),   // #2C2C2E
    Color(red: 0.369, green: 0.369, blue: 0.388),   // #5E5E63
    Color(red: 0.227, green: 0.227, blue: 0.235)    // #3A3A3C
]

private func trollPointerColor(forColorIndex colorIndex: Int) -> Color {
    trollPointerColors[((colorIndex % trollPointerColors.count) + trollPointerColors.count) % trollPointerColors.count]
}

private struct TrollAgentCursorArrowShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: rect.height * 0.88))
        path.addLine(to: CGPoint(x: rect.width * 0.28, y: rect.height * 0.68))
        path.addLine(to: CGPoint(x: rect.width * 0.48, y: rect.height))
        path.addLine(to: CGPoint(x: rect.width * 0.64, y: rect.height * 0.92))
        path.addLine(to: CGPoint(x: rect.width * 0.44, y: rect.height * 0.60))
        path.addLine(to: CGPoint(x: rect.width * 0.78, y: rect.height * 0.56))
        path.closeSubpath()
        return path
    }
}

private struct TrollControlOverlayView: View {
    @ObservedObject var controlOverlay: TrollControlOverlay
    let screenFrame: CGRect
    @State private var isBorderBreathing = false

    private var primaryScreenHeight: CGFloat {
        NSScreen.screens.first?.frame.height ?? screenFrame.height
    }

    private func localPoint(for eventLocation: CGPoint) -> CGPoint? {
        TrollControlOverlay.overlayLocalPoint(
            forEventLocation: eventLocation,
            screenFrame: screenFrame,
            primaryScreenHeight: primaryScreenHeight
        )
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // A plain grey frame while Troll works (no glow): a light line
            // on a dark one, so it shows on light and dark screens.
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(trollAccentColor, lineWidth: 3)
                .opacity(isBorderBreathing ? 0.9 : 0.55)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(red: 0.820, green: 0.820, blue: 0.839), lineWidth: 1)
                .padding(3)
                .opacity(isBorderBreathing ? 0.9 : 0.55)

            ForEach(controlOverlay.activeClickRipples) { clickRipple in
                if let rippleCenter = localPoint(for: clickRipple.eventLocation) {
                    ClickRippleView(rippleColor: trollPointerColor(forColorIndex: clickRipple.colorIndex))
                        .position(rippleCenter)
                }
            }

            ForEach(controlOverlay.agentPointers) { agentPointer in
                if let pointerLocalPoint = localPoint(for: agentPointer.eventLocation) {
                    TrollAgentPointerView(
                        pointerLabel: agentPointer.label,
                        pointerColor: trollPointerColor(forColorIndex: agentPointer.colorIndex)
                    )
                    .offset(x: pointerLocalPoint.x, y: pointerLocalPoint.y)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .ignoresSafeArea()
        .onAppear {
            withAnimation(.easeInOut(duration: 1.4).repeatForever(autoreverses: true)) {
                isBorderBreathing = true
            }
        }
    }
}

/// One task's cursor: an arrow plus a capsule naming the task.
private struct TrollAgentPointerView: View {
    let pointerLabel: String
    let pointerColor: Color

    var body: some View {
        ZStack(alignment: .topLeading) {
            TrollAgentCursorArrowShape()
                .fill(pointerColor)
                .overlay(
                    TrollAgentCursorArrowShape()
                        .stroke(Color.white, lineWidth: 1.5)
                )
                .frame(width: 20, height: 22)
                .shadow(color: Color.black.opacity(0.4), radius: 3, x: 0, y: 1.5)

            HStack(spacing: 4) {
                Circle()
                    .fill(Color.white)
                    .frame(width: 5, height: 5)
                Text(pointerLabel)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(pointerColor))
            .shadow(color: Color.black.opacity(0.35), radius: 4, x: 0, y: 2)
            .fixedSize()
            .offset(x: 13, y: 16)
        }
    }
}

private struct ClickRippleView: View {
    let rippleColor: Color
    @State private var hasExpanded = false

    var body: some View {
        Circle()
            .stroke(rippleColor, lineWidth: 3)
            .frame(width: 44, height: 44)
            .scaleEffect(hasExpanded ? 1.0 : 0.2)
            .opacity(hasExpanded ? 0 : 1)
            .onAppear {
                withAnimation(.easeOut(duration: 0.6)) {
                    hasExpanded = true
                }
            }
    }
}
