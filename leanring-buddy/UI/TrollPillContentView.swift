//
//  TrollPillContentView.swift
//  leanring-buddy
//
//  What the island under the notch looks like. Fed with plain values (no
//  CompanionManager), so it can also be drawn on its own to check the look.
//
//    [✕]  [waveform | spinner | pulse | heart]  [status text]  [Troll Care]  [✓]
//    ✕  cancel everything (or "no" to a question, or dismiss a notice)
//    ✓  send now while listening, or "yes" to a question
//    Troll Care button: opens the Troll Care window; a blue eye while the
//    camera is watching.
//
//  Glass like the Troll Care panels (the user asked for the same
//  glassmorphism look): the screen behind shows through, blurred.
//

import SwiftUI

enum TrollPillMode: Equatable {
    case hidden
    case listening
    case thinking
    case speaking
    case working(statusText: String)
    case askingPermission(question: String)
    /// A short Troll Care text (eye rest, too close, welcome back…), shown
    /// for a few seconds — readable also when the sound is off.
    case careNotice(text: String)
}

struct TrollIslandContentView: View {
    let pillMode: TrollPillMode
    let audioLevel: CGFloat
    let isCameraWatching: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void
    let onOpenTrollCare: () -> Void

    /// Height of the visible content row below the notch.
    static let contentRowHeight: CGFloat = 28

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                Spacer(minLength: 0) // the notch area: hidden behind the camera housing
                contentRow
                    .frame(height: Self.contentRowHeight)
            }
            .frame(width: islandWidth)
            .background(islandGlass)
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
        }
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: islandWidth)
    }

    /// Flat on top (it hangs from the screen edge), rounded below.
    private var islandShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 0,
            bottomLeadingRadius: 14,
            bottomTrailingRadius: 14,
            topTrailingRadius: 0,
            style: .continuous
        )
    }

    /// The same glass as the Troll Care panels: system Liquid Glass on
    /// macOS 26 and later, a frosted material before. The thin dark veil
    /// keeps the white text readable over a bright window or menu bar.
    @ViewBuilder
    private var islandGlass: some View {
        if #available(macOS 26.0, *) {
            islandShape
                .fill(TrollHUD.glassTint)
                .glassEffect(.regular, in: islandShape)
        } else {
            ZStack {
                islandShape.fill(.ultraThinMaterial)
                islandShape.fill(TrollHUD.glassTint)
            }
            .overlay(islandShape.strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
            .shadow(color: .black.opacity(0.18), radius: 8, x: 0, y: 3)
        }
    }

    /// Compact while listening/thinking, wider when there is text to show.
    private var islandWidth: CGFloat {
        statusText == nil ? 200 : 340
    }

    private var statusText: String? {
        switch pillMode {
        case .working(let workingStatusText): return workingStatusText
        case .askingPermission(let question): return question
        case .careNotice(let noticeText): return noticeText
        case .hidden, .listening, .thinking, .speaking: return nil
        }
    }

    private var contentRow: some View {
        HStack(spacing: 7) {
            islandButton(systemImageName: "xmark", isPrimary: false, action: onCancel)
                .help("Stop")
                .accessibilityLabel("Stop")

            stateIndicator
                .frame(width: 26, height: 14)

            if let statusText {
                Text(statusText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.95))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            } else {
                Text(idleLabel)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(Color.white.opacity(0.92))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            trollCareButton

            islandButton(systemImageName: "checkmark", isPrimary: true, action: onConfirm)
                .help("Send / Yes")
                .accessibilityLabel("Send or yes")
        }
        .padding(.horizontal, 7)
    }

    /// Opens the Troll Care window. A blue eye while the camera is watching
    /// (so the camera state is always visible), a heart otherwise.
    private var trollCareButton: some View {
        Button(action: onOpenTrollCare) {
            Image(systemName: isCameraWatching ? "eye.fill" : "heart")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(isCameraWatching ? TrollHUD.accent : Color.white.opacity(0.75))
                .frame(width: 18, height: 18)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .help(isCameraWatching
            ? "Open Troll Care — the camera is watching for tiredness (numbers only, on this Mac)"
            : "Open Troll Care")
        .accessibilityLabel(isCameraWatching ? "Open Troll Care, camera watching" : "Open Troll Care")
    }

    private var idleLabel: String {
        switch pillMode {
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .speaking, .hidden, .working, .askingPermission, .careNotice: return "Troll"
        }
    }

    @ViewBuilder
    private var stateIndicator: some View {
        switch pillMode {
        case .listening:
            TrollPillWaveformView(audioLevel: audioLevel)
        case .thinking, .working:
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.mini)
                .tint(.white)
        case .speaking:
            TrollPillSpeakingBarsView()
        case .askingPermission:
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(TrollHUD.warning)
        case .careNotice:
            Image(systemName: "heart.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(TrollHUD.accent)
        case .hidden:
            TrollPillWaveformView(audioLevel: 0)
        }
    }

    private func islandButton(systemImageName: String, isPrimary: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImageName)
                .font(.system(size: 7, weight: .heavy))
                .foregroundColor(isPrimary ? Color.black.opacity(0.85) : Color.white.opacity(0.90))
                .frame(width: 18, height: 18)
                .background(Circle().fill(isPrimary ? Color.white : Color.white.opacity(0.16)))
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }
}

/// Bars that grow with the microphone level.
private struct TrollPillWaveformView: View {
    let audioLevel: CGFloat

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<6, id: \.self) { barIndex in
                let barWeight: CGFloat = [0.5, 0.8, 1.0, 0.9, 0.7, 0.45][barIndex]
                Capsule()
                    .fill(Color.white.opacity(0.90))
                    .frame(width: 2.5, height: max(2.5, 12 * audioLevel * barWeight * 1.6))
            }
        }
        .animation(.easeOut(duration: 0.08), value: audioLevel)
    }
}

/// Gentle moving bars while Troll speaks.
private struct TrollPillSpeakingBarsView: View {
    @State private var isRaised = false

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<6, id: \.self) { barIndex in
                Capsule()
                    .fill(TrollHUD.accent)
                    .frame(width: 2.5, height: isRaised == (barIndex % 2 == 0) ? 11 : 4)
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 0.38).repeatForever(autoreverses: true)) {
                isRaised = true
            }
        }
    }
}
