//
//  TrollPanelComponents.swift
//  leanring-buddy
//
//  Building blocks of the menu-bar control panel (the panel for switching
//  brain, wake word and learning — NOT the voice island/pill): the logo mark,
//  the header, a "pick one of these" tile grid, and a toggle row.
//
//  Each view takes plain values, so the panel can be rendered and checked
//  without the rest of the app. Colors: black, white and greys — the user
//  asked on 2026-11-16 for grey everywhere instead of the blue.
//

import SwiftUI

enum TrollBrand {
    /// Troll's accent, a light grey (#D1D1D6): the selected brain, icons, status.
    static let accent = Color(red: 0.820, green: 0.820, blue: 0.839)
    /// A switch that is on: mid grey, so the white knob stands out (3.3 : 1).
    static let switchOnTrack = Color(red: 0.557, green: 0.557, blue: 0.576)
    static let panelBackground = Color(red: 0.067, green: 0.067, blue: 0.071)
    /// The menu-bar panel is glass (asked for on 2026-11-16, like the Troll
    /// Care panels and the pill): this dark veil keeps its small white text
    /// readable over any desktop.
    static let panelGlassTint = Color(red: 0.067, green: 0.067, blue: 0.071).opacity(0.62)
    static let tileBackground = Color.white.opacity(0.05)
    static let tileHoverBackground = Color.white.opacity(0.09)
    static let hairline = Color.white.opacity(0.09)
    static let textPrimary = Color.white
    static let textSecondary = Color.white.opacity(0.62)
    static let textTertiary = Color.white.opacity(0.38)
}

/// The logo mark — a ring with two "^ ^" eyes (asset TrollLogoMark, cut from logo/new.png).
struct TrollLogoMarkView: View {
    var sideLength: CGFloat = 26
    var tintColor: Color = TrollBrand.textPrimary

    var body: some View {
        Image("TrollLogoMark")
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: sideLength, height: sideLength)
            .foregroundColor(tintColor)
            .accessibilityLabel("Troll")
    }
}

/// Logo, name, what Troll is doing right now, and the close button.
struct TrollPanelHeaderView: View {
    let statusText: String
    let statusColor: Color
    let hintText: String
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                TrollLogoMarkView(sideLength: 30)

                HStack(spacing: 0) {
                    // Same split as the logo: the name's last letters in grey.
                    Text("T").foregroundColor(TrollBrand.textPrimary)
                    Text("roll").foregroundColor(TrollBrand.accent)
                }
                .font(.system(size: 19, weight: .bold, design: .rounded))

                Spacer(minLength: 8)

                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: statusColor.opacity(0.7), radius: 4)
                    Text(statusText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(TrollBrand.textSecondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(0.06)))

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(TrollBrand.textTertiary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.white.opacity(0.07)))
                }
                .buttonStyle(.plain)
                .pointerCursor()
                .help("Close")
            }

            // Own full-width line: next to the name it was cut off ("double-t…").
            Text(hintText)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(TrollBrand.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

/// One choice in a TrollChoiceGrid.
struct TrollChoiceOption: Identifiable, Equatable {
    let id: String
    let systemIconName: String
    let title: String
    let subtitle: String
    /// One sentence shown under the grid while this option is selected.
    let explanation: String
}

/// "Pick one" as tiles: every option is visible and one click away, and the
/// selected one is filled with the light grey accent.
struct TrollChoiceGrid: View {
    let sectionTitle: String
    let options: [TrollChoiceOption]
    let selectedOptionID: String
    let onSelect: (String) -> Void

    private let gridColumns = [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(sectionTitle.uppercased())
                .font(.system(size: 10, weight: .bold))
                .kerning(0.8)
                .foregroundColor(TrollBrand.textTertiary)

            LazyVGrid(columns: gridColumns, spacing: 8) {
                ForEach(options) { option in
                    TrollChoiceTile(
                        option: option,
                        isSelected: option.id == selectedOptionID,
                        onSelect: { onSelect(option.id) }
                    )
                }
            }

            if let selectedOption = options.first(where: { $0.id == selectedOptionID }) {
                Text(selectedOption.explanation)
                    .font(.system(size: 11))
                    .foregroundColor(TrollBrand.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct TrollChoiceTile: View {
    let option: TrollChoiceOption
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Image(systemName: option.systemIconName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(isSelected ? Color.black : TrollBrand.accent)
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(option.title)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(isSelected ? Color.black : TrollBrand.textPrimary)
                    Text(option.subtitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(isSelected ? Color.black.opacity(0.62) : TrollBrand.textTertiary)
                }
                .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? TrollBrand.accent : (isHovered ? TrollBrand.tileHoverBackground : TrollBrand.tileBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isSelected ? Color.clear : TrollBrand.hairline, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .onHover { isHovered = $0 }
        .accessibilityLabel("\(option.title) \(option.subtitle)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A setting that is simply on or off.
struct TrollToggleRow: View {
    let systemIconName: String
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemIconName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(isOn ? TrollBrand.accent : TrollBrand.textTertiary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(TrollBrand.textPrimary)
                Text(subtitle)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(TrollBrand.textTertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            TrollSwitch(isOn: $isOn, accessibilityTitle: title)
        }
        .padding(.vertical, 5)
    }
}

/// A small on/off switch drawn by Troll. The system switch is not used
/// because the control panel never becomes the key window, and macOS draws
/// switches in a non-key window gray whether they are on or off.
struct TrollSwitch: View {
    @Binding var isOn: Bool
    let accessibilityTitle: String
    /// The light Troll Care pages pass their own colours; dark panels keep these.
    var onTrackColor: Color = TrollBrand.switchOnTrack
    /// Darker than the glass, so on and off differ by more than the knob (≥ 3 : 1).
    var offTrackColor: Color = Color.black.opacity(0.32)

    private let trackWidth: CGFloat = 34
    private let trackHeight: CGFloat = 20
    private let knobDiameter: CGFloat = 16

    var body: some View {
        Button(action: { isOn.toggle() }) {
            Capsule()
                .fill(isOn ? onTrackColor : offTrackColor)
                .frame(width: trackWidth, height: trackHeight)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle()
                        .fill(Color.white)
                        .frame(width: knobDiameter, height: knobDiameter)
                        .shadow(color: Color.black.opacity(0.3), radius: 1.5, x: 0, y: 1)
                        .padding(.horizontal, (trackHeight - knobDiameter) / 2)
                }
                .animation(.easeOut(duration: 0.15), value: isOn)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}
