//
//  TrollEdgeBarView.swift
//  leanring-buddy
//
//  Troll Care's side bar: a small black bar that grows out of the right
//  screen edge (like the notch grows out of the top) with one ring per key
//  point — focus, the break countdown, eye rest. Pointing at a ring opens a
//  small card with the few facts behind it and, for the break, "+5 min" /
//  "+15 min" / pause. The user asked for exactly this: only the important
//  points, always in view, nothing to open.
//
//  This file is how it looks, fed with plain values so it can be drawn
//  without the app. The window is UI/TrollEdgeBarWindow.swift.
//

import AppKit
import SwiftUI

/// The bar's outline: flat against the screen edge on the right, rounded on
/// the left, with two small "ears" that curve into the edge above and below.
struct TrollEdgeBarShape: Shape {
    var cornerRadius: CGFloat = 20
    var earRadius: CGFloat = 12

    func path(in rect: CGRect) -> Path {
        var barPath = Path()
        let top = rect.minY + earRadius
        let bottom = rect.maxY - earRadius
        barPath.move(to: CGPoint(x: rect.maxX, y: rect.minY))
        barPath.addQuadCurve(to: CGPoint(x: rect.maxX - earRadius, y: top), control: CGPoint(x: rect.maxX, y: top))
        barPath.addLine(to: CGPoint(x: rect.minX + cornerRadius, y: top))
        barPath.addQuadCurve(to: CGPoint(x: rect.minX, y: top + cornerRadius), control: CGPoint(x: rect.minX, y: top))
        barPath.addLine(to: CGPoint(x: rect.minX, y: bottom - cornerRadius))
        barPath.addQuadCurve(to: CGPoint(x: rect.minX + cornerRadius, y: bottom), control: CGPoint(x: rect.minX, y: bottom))
        barPath.addLine(to: CGPoint(x: rect.maxX - earRadius, y: bottom))
        barPath.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.maxY), control: CGPoint(x: rect.maxX, y: bottom))
        barPath.closeSubpath()
        return barPath
    }
}

/// Pointer in/out that also works while Troll is not the active app (a
/// menu-bar app almost never is; SwiftUI's own hover needs an active window).
struct TrollAlwaysActiveHoverArea: NSViewRepresentable {
    let onHoverChanged: (Bool) -> Void

    final class HoverTrackingView: NSView {
        var onHoverChanged: ((Bool) -> Void)?
        private var hoverTrackingArea: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
            let newTrackingArea = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(newTrackingArea)
            hoverTrackingArea = newTrackingArea
        }

        override func mouseEntered(with event: NSEvent) { onHoverChanged?(true) }
        override func mouseExited(with event: NSEvent) { onHoverChanged?(false) }
    }

    func makeNSView(context: Context) -> HoverTrackingView {
        let hoverTrackingView = HoverTrackingView()
        hoverTrackingView.onHoverChanged = onHoverChanged
        return hoverTrackingView
    }

    func updateNSView(_ nsView: HoverTrackingView, context: Context) {
        nsView.onHoverChanged = onHoverChanged
    }
}

struct TrollEdgeBarContentView: View {
    let keyPoints: [TrollKeyPoint]
    let careStateTitle: String
    let careStateIconName: String
    let nextBreakReminderDate: Date?
    let isBreakReminderPaused: Bool
    let onPostponeBreak: (Int) -> Void
    let onSetBreakReminderPaused: (Bool) -> Void
    let onOpenTrollCare: () -> Void
    /// Only for drawing a fixed state (the probe): the card that is open.
    var initiallyOpenKind: TrollKeyPoint.Kind? = nil
    /// Hidden by the user: only a small tab stays at the screen edge.
    var isCollapsed = false
    var onSetCollapsed: (Bool) -> Void = { _ in }

    @State private var openKind: TrollKeyPoint.Kind?
    @State private var pendingCloseWorkItem: DispatchWorkItem?

    static let barWidth: CGFloat = 58
    static let ringDiameter: CGFloat = 38
    static let slotHeight: CGFloat = 70
    static let stateHeight: CGFloat = 34
    static let cardWidth: CGFloat = 236
    private static let earRadius: CGFloat = 12

    /// Height of the whole bar for a number of rings.
    static func barHeight(ringCount: Int) -> CGFloat {
        earRadius * 2 + stateHeight + CGFloat(ringCount) * slotHeight + 10
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Spacer(minLength: 0)
            if isCollapsed {
                collapsedTab
            } else if let shownKind = openKind ?? initiallyOpenKind, let shownPoint = keyPoints.first(where: { $0.kind == shownKind }) {
                card(for: shownPoint)
                    .padding(.top, cardTopPadding(for: shownKind))
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
            }
            if !isCollapsed { bar }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .environment(\.colorScheme, .dark)
        .animation(.easeOut(duration: 0.16), value: openKind)
    }

    private func cardTopPadding(for kind: TrollKeyPoint.Kind) -> CGFloat {
        let ringIndex = CGFloat(keyPoints.firstIndex(where: { $0.kind == kind }) ?? 0)
        return Self.earRadius + Self.stateHeight + ringIndex * Self.slotHeight
    }

    // MARK: The bar

    private var bar: some View {
        VStack(spacing: 0) {
            Button(action: onOpenTrollCare) {
                Image(systemName: careStateIconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(TrollHUD.accent)
                    .frame(width: Self.barWidth, height: Self.stateHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("\(careStateTitle) — open Troll Care")
            .accessibilityLabel("Status: \(careStateTitle). Open Troll Care")

            ForEach(keyPoints) { keyPoint in
                ringSlot(keyPoint)
            }
            Button(action: { onSetCollapsed(true) }) {
                Image(systemName: "chevron.compact.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color.white.opacity(0.45))
                    .frame(width: Self.barWidth, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointerCursor()
            .help("Hide the side bar (a small tab stays at the edge)")
            .accessibilityLabel("Hide the side bar")
        }
        .padding(.top, Self.earRadius)
        .padding(.bottom, Self.earRadius + 10)
        .frame(width: Self.barWidth)
        .background(TrollEdgeBarShape(earRadius: Self.earRadius).fill(Color.black))
    }

    /// Greys only: a low focus number is not an alarm, so the focus ring stays
    /// grey; the break and eye-rest rings turn amber when their moment is near.
    private func ringColor(_ keyPoint: TrollKeyPoint) -> Color {
        if keyPoint.level == .unknown { return TrollHUD.textTertiary }
        if keyPoint.kind == .focus { return TrollHUD.accent }
        return TrollHUD.color(for: keyPoint.level)
    }

    private func ringSlot(_ keyPoint: TrollKeyPoint) -> some View {
        Button(action: { openKind = (openKind == keyPoint.kind) ? nil : keyPoint.kind }) {
            VStack(spacing: 5) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.14), lineWidth: 3.5)
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0.02, min(1, keyPoint.progress))))
                        .stroke(ringColor(keyPoint), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .opacity(keyPoint.level == .unknown ? 0 : 1)
                        .animation(.easeOut(duration: 0.5), value: keyPoint.progress)
                    Image(systemName: keyPoint.systemIconName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(Color.white.opacity(0.92))
                }
                .frame(width: Self.ringDiameter, height: Self.ringDiameter)
                Text(keyPoint.label)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(width: Self.barWidth, height: Self.slotHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .background(TrollAlwaysActiveHoverArea { isInside in pointerMoved(isInside: isInside, kind: keyPoint.kind) })
        .accessibilityLabel(keyPoint.title)
    }

    /// What stays when the bar is hidden: a small tab at the edge.
    private var collapsedTab: some View {
        Button(action: { onSetCollapsed(false) }) {
            Image(systemName: "chevron.compact.left")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Color.white.opacity(0.7))
                .frame(width: 16, height: 56)
                .background(TrollEdgeBarShape(cornerRadius: 8, earRadius: 6).fill(Color.black))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .padding(.top, Self.earRadius + Self.stateHeight)
        .help("Show Troll Care's side bar")
        .accessibilityLabel("Show the side bar")
    }

    // MARK: The card

    private func card(for keyPoint: TrollKeyPoint) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: keyPoint.systemIconName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(ringColor(keyPoint))
                // The break card counts down by the second while it is open.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(keyPoint.kind == .breakTimer ? breakTitle(fallback: keyPoint.title) : keyPoint.title)
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
            }
            ForEach(keyPoint.detailLines, id: \.self) { detailLine in
                Text(detailLine)
                    .font(.system(size: 11))
                    .foregroundColor(Color.white.opacity(0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if keyPoint.kind == .breakTimer {
                HStack(spacing: 6) {
                    cardButton(isBreakReminderPaused ? "Resume" : "Pause") { onSetBreakReminderPaused(!isBreakReminderPaused) }
                    if !isBreakReminderPaused {
                        cardButton("+5 min") { onPostponeBreak(5) }
                        cardButton("+15 min") { onPostponeBreak(15) }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .frame(width: Self.cardWidth, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.black))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .background(TrollAlwaysActiveHoverArea { isInside in pointerMoved(isInside: isInside, kind: keyPoint.kind) })
    }

    /// "Break in 12:34", counted every second while the card is open.
    private func breakTitle(fallback: String) -> String {
        guard !isBreakReminderPaused, let nextBreakReminderDate else { return fallback }
        let secondsLeft = Int(nextBreakReminderDate.timeIntervalSinceNow)
        guard secondsLeft > 0 else { return fallback }
        return String(format: "Break in %d:%02d", secondsLeft / 60, secondsLeft % 60)
    }

    private func cardButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.14)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    // MARK: Opening and closing the card

    /// Over a ring or its card: open. Left both: close after a moment, so
    /// the pointer can travel from the ring to the card.
    private func pointerMoved(isInside: Bool, kind: TrollKeyPoint.Kind) {
        pendingCloseWorkItem?.cancel()
        pendingCloseWorkItem = nil
        if isInside {
            openKind = kind
            return
        }
        let closeWorkItem = DispatchWorkItem { openKind = nil }
        pendingCloseWorkItem = closeWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: closeWorkItem)
    }
}
