//
//  TrollCarePageComponents.swift
//  leanring-buddy
//
//  The light pages of the Troll Care window (Home, Analysis, Settings), laid
//  out like the user's reference — Wispr Flow's window, 2026-11-16: a
//  frosted sidebar, one light sheet, flat cards with big numbers, bars and a
//  grid of days. Ordinary product design on purpose: flat fills, hairline
//  borders, greys only (one charcoal accent), no gradients, glows or blurred colour blobs
//  (the user: "jangan pakai ai slop design yang gradient glow"). The Camera
//  page keeps the dark glass HUD (TrollCareHUDComponents.swift).
//

import AppKit
import SwiftUI

// MARK: - Look

enum TrollCarePage {
    // Neutral greys (the user, 2026-11-16: grey everywhere, not Wispr Flow's
    // cream and teal). Like macOS's Graphite accent, only a warning (amber)
    // and an alarm (red) keep a colour. Every text colour below is at least
    // 4.5 : 1 on the card colour (WCAG AA for small text).
    static let sheet = Color(red: 0.969, green: 0.969, blue: 0.973)          // #F7F7F8
    static let card = Color(red: 0.933, green: 0.933, blue: 0.941)           // #EEEEF0
    static let hairline = Color(red: 0.863, green: 0.863, blue: 0.878)       // #DCDCE0
    /// The empty part of gauges, bars and day squares.
    static let track = Color(red: 0.890, green: 0.890, blue: 0.906)          // #E3E3E7
    static let switchOffTrack = Color(red: 0.780, green: 0.780, blue: 0.800) // #C7C7CC
    static let textPrimary = Color(red: 0.110, green: 0.110, blue: 0.118)    // #1C1C1E  14.7 : 1
    static let textSecondary = Color(red: 0.282, green: 0.282, blue: 0.290)  // #48484A   7.9 : 1
    static let textTertiary = Color(red: 0.369, green: 0.369, blue: 0.388)   // #5E5E63   5.6 : 1
    static let accent = Color(red: 0.227, green: 0.227, blue: 0.235)         // #3A3A3C charcoal, 9.8 : 1
    static let accentPressed = Color(red: 0.173, green: 0.173, blue: 0.180)  // #2C2C2E
    /// "Good" is not a colour: plain charcoal.
    static let good = Color(red: 0.227, green: 0.227, blue: 0.235)           // #3A3A3C
    static let warning = Color(red: 0.541, green: 0.353, blue: 0.0)          // #8A5A00 amber, 5.1 : 1
    static let danger = Color(red: 0.702, green: 0.149, blue: 0.118)         // #B3261E red, 5.6 : 1
    /// Bars that carry no text.
    static let goodFill = Color(red: 0.557, green: 0.557, blue: 0.576)       // #8E8E93
    static let warningFill = Color(red: 0.851, green: 0.643, blue: 0.255)    // #D9A441
    static let dangerFill = Color(red: 0.788, green: 0.329, blue: 0.290)     // #C9544A
    /// A bar for time spent on a distraction: darker grey, white text 6.0 : 1.
    static let distractionBar = Color(red: 0.388, green: 0.388, blue: 0.400) // #636366
    /// Day squares, lightest to darkest (levels 1…4; level 0 = `track`).
    static let dayLevelColors = [
        Color(red: 0.820, green: 0.820, blue: 0.839),                         // #D1D1D6
        Color(red: 0.682, green: 0.682, blue: 0.698),                         // #AEAEB2
        Color(red: 0.486, green: 0.486, blue: 0.502),                         // #7C7C80
        accent
    ]

    /// A value next to its label: normal text unless it needs attention.
    static func valueColor(for careLevel: TrollCareLevel) -> Color {
        switch careLevel {
        case .warning: return warning
        case .critical: return danger
        case .good, .unknown: return textPrimary
        }
    }

    static func meterFillColor(for careLevel: TrollCareLevel) -> Color {
        switch careLevel {
        case .good: return goodFill
        case .warning: return warningFill
        case .critical: return dangerFill
        case .unknown: return track
        }
    }
}

// MARK: - Window

/// The window's own frosted background (the standard macOS sidebar
/// material): the sidebar sits straight on it, the page on a sheet above it.
struct TrollWindowFrostedBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let frostedView = NSVisualEffectView()
        frostedView.material = .sidebar
        frostedView.blendingMode = .behindWindow
        frostedView.state = .followsWindowActiveState
        return frostedView
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Light pages get the light system look (traffic lights, frosted sidebar)
/// and the Camera page the dark one — whatever the Mac itself is set to.
struct TrollWindowAppearance: NSViewRepresentable {
    let isDark: Bool

    final class AppearanceSettingView: NSView {
        var isDark = false {
            didSet { applyAppearanceToWindow() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyAppearanceToWindow()
        }

        private func applyAppearanceToWindow() {
            let wantedAppearanceName: NSAppearance.Name = isDark ? .darkAqua : .aqua
            guard let window, window.appearance?.name != wantedAppearanceName else { return }
            // Outside SwiftUI's update pass: the window's look feeds back into
            // the views' environment.
            DispatchQueue.main.async { [weak window] in
                window?.appearance = NSAppearance(named: wantedAppearanceName)
            }
        }
    }

    func makeNSView(context: Context) -> AppearanceSettingView {
        let appearanceSettingView = AppearanceSettingView()
        appearanceSettingView.isDark = isDark
        return appearanceSettingView
    }

    func updateNSView(_ nsView: AppearanceSettingView, context: Context) {
        nsView.isDark = isDark
    }
}

// MARK: - Sidebar

/// The left column: Troll Care's name, what Troll understands the user to
/// be doing, and the pages. Light beside the light pages, dark beside Camera.
struct TrollCareSidebar: View {
    @Binding var selectedTab: TrollCareTab
    let careStateTitle: String
    let careStateIconName: String
    let careStateMinutes: Int
    let isDark: Bool

    static let width: CGFloat = 220

    private var primaryTextColor: Color { isDark ? TrollHUD.textPrimary : TrollCarePage.textPrimary }
    private var secondaryTextColor: Color { isDark ? TrollHUD.textSecondary : TrollCarePage.textSecondary }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                TrollLogoMarkView(sideLength: 24, tintColor: isDark ? TrollHUD.textPrimary : TrollCarePage.accent)
                Text("Troll Care")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(primaryTextColor)
            }
            .padding(.horizontal, 10)

            HStack(spacing: 6) {
                Image(systemName: careStateIconName)
                    .font(.system(size: 11, weight: .semibold))
                Text(careStateMinutes > 0 ? "\(careStateTitle) · \(careStateMinutes) min" : careStateTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(secondaryTextColor)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .help("What Troll understands you to be doing right now.")
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Status: \(careStateTitle)")

            VStack(spacing: 2) {
                navigationRow(.home)
                navigationRow(.analysis)
                navigationRow(.camera)
            }
            .padding(.top, 24)

            Spacer(minLength: 16)

            navigationRow(.settings)
        }
        // The window's traffic lights sit above the name.
        .padding(.top, 52)
        .padding(.horizontal, 10)
        .padding(.bottom, 16)
        .frame(width: Self.width, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func navigationRow(_ careTab: TrollCareTab) -> some View {
        TrollSidebarRow(careTab: careTab, isSelected: selectedTab == careTab, isDark: isDark) {
            selectedTab = careTab
        }
    }
}

private struct TrollSidebarRow: View {
    let careTab: TrollCareTab
    let isSelected: Bool
    let isDark: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: careTab.systemIconName)
                    .font(.system(size: 14, weight: .medium))
                    .frame(width: 20)
                Text(careTab.rawValue)
                    .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                Spacer(minLength: 0)
            }
            .foregroundColor(textColor)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(rowShape.fill(backgroundColor))
            .contentShape(rowShape)
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var textColor: Color {
        if isDark { return isSelected ? TrollHUD.textPrimary : TrollHUD.textSecondary }
        return isSelected ? TrollCarePage.textPrimary : TrollCarePage.textSecondary
    }

    private var backgroundColor: Color {
        if isSelected { return isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.07) }
        if isHovered { return isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.04) }
        return Color.clear
    }
}

// MARK: - Cards and text

/// A flat card on the light sheet: hairline border, no shadow.
struct TrollPageCard<CardContent: View>: View {
    var title: String? = nil
    /// Small capitals at the right of the title ("LAST 10 MIN").
    var caption: String? = nil
    @ViewBuilder let content: () -> CardContent

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 14) {
            if title != nil || caption != nil {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let title {
                        Text(title)
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(TrollCarePage.textPrimary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if let caption {
                        TrollPageCapsLabel(text: caption)
                    }
                }
            }
            content()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardShape.fill(TrollCarePage.card))
        .overlay(cardShape.strokeBorder(TrollCarePage.hairline, lineWidth: 1))
    }
}

/// "WORDS PER MINUTE"-style label: small capitals with a little spacing.
struct TrollPageCapsLabel: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.9)
            .foregroundColor(TrollCarePage.textSecondary)
            .lineLimit(1)
    }
}

/// The top of a number card: the big value and what it is.
struct TrollPageBigNumber: View {
    let valueText: String
    let label: String
    var helpText: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(valueText)
                .font(.system(size: 32, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(TrollCarePage.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            HStack(spacing: 6) {
                TrollPageCapsLabel(text: label)
                if let helpText {
                    Image(systemName: "info.circle")
                        .font(.system(size: 12))
                        .foregroundColor(TrollCarePage.textTertiary)
                        .help(helpText)
                        .accessibilityLabel(helpText)
                }
            }
        }
    }
}

/// "Next break question ……… in 28 min".
struct TrollPageDetailRow: View {
    let title: String
    let valueText: String
    var valueColor: Color = TrollCarePage.textPrimary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 13))
                .foregroundColor(TrollCarePage.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(valueText)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .foregroundColor(valueColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

struct TrollPageDivider: View {
    var body: some View {
        Rectangle()
            .fill(TrollCarePage.hairline)
            .frame(height: 1)
    }
}

/// A sentence with a small icon in front ("✦ You told Troll …").
struct TrollPageIconLine: View {
    let systemIconName: String
    let text: String
    var iconColor: Color = TrollCarePage.accent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemIconName)
                .font(.system(size: 12))
                .foregroundColor(iconColor)
                .frame(width: 16)
            Text(text)
                .font(.system(size: 13))
                .foregroundColor(TrollCarePage.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Body text on a card that wraps instead of being cut off.
struct TrollPageNote: View {
    let text: String
    var color: Color = TrollCarePage.textSecondary

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Controls

/// A plain button: white with a hairline, or the accent colour when it is
/// the one thing to do on a card.
struct TrollPageButton: View {
    let title: String
    var systemIconName: String? = nil
    var isProminent = false
    var isEnabled = true
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let buttonShape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button(action: action) {
            HStack(spacing: 6) {
                if let systemIconName {
                    Image(systemName: systemIconName)
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundColor(isProminent ? Color.white : TrollCarePage.textPrimary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(buttonShape.fill(fillColor))
            .overlay(buttonShape.strokeBorder(isProminent ? Color.clear : TrollCarePage.hairline, lineWidth: 1))
            .contentShape(buttonShape)
        }
        .buttonStyle(.plain)
        .pointerCursor()
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.45)
        .onHover { isHovered = $0 && isEnabled }
    }

    private var fillColor: Color {
        if isProminent { return isHovered ? TrollCarePage.accentPressed : TrollCarePage.accent }
        return isHovered ? TrollCarePage.sheet : Color.white
    }
}

/// "Scattered ▬▬▬──── 35 %" — a flat bar with the number as text.
struct TrollPageMeterRow: View {
    let title: String
    let percent: Int
    /// False where a high number is bad (scattered, stuck).
    var isHigherBetter = true

    private var careLevel: TrollCareLevel {
        let goodness = isHigherBetter ? percent : 100 - percent
        if goodness >= 70 { return .good }
        if goodness >= 40 { return .warning }
        return .critical
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(TrollCarePage.textSecondary)
                Spacer(minLength: 8)
                Text("\(percent) %")
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .foregroundColor(TrollCarePage.valueColor(for: careLevel))
            }
            GeometryReader { meterGeometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(TrollCarePage.track)
                    Capsule()
                        .fill(TrollCarePage.meterFillColor(for: careLevel))
                        .frame(width: meterGeometry.size.width * CGFloat(max(0, min(100, percent))) / 100)
                }
            }
            .frame(height: 6)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Charts

/// The half ring from the reference: a flat track and a flat accent arc.
struct TrollPageHalfGauge: View {
    /// 0…1
    let progress: Double
    var lineWidth: CGFloat = 14

    var body: some View {
        ZStack {
            TrollHalfArc(progress: 1, lineWidth: lineWidth)
                .stroke(TrollCarePage.track, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            TrollHalfArc(progress: max(0, min(1, progress)), lineWidth: lineWidth)
                .stroke(TrollCarePage.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .opacity(progress > 0 ? 1 : 0)
        }
        .animation(.easeOut(duration: 0.4), value: progress)
    }
}

/// The upper half of a circle, from the left end over the top; its centre
/// sits on the bottom edge (minus half the line, so the round ends fit).
struct TrollHalfArc: Shape {
    var progress: Double
    let lineWidth: CGFloat

    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let radius = max(0, min(rect.width / 2, rect.height) - lineWidth / 2)
        let arcCenter = CGPoint(x: rect.midX, y: rect.maxY - lineWidth / 2)
        var arcPath = Path()
        arcPath.addArc(center: arcCenter, radius: radius, startAngle: .degrees(180), endAngle: .degrees(180 + 180 * progress), clockwise: false)
        return arcPath
    }
}

/// Bars like the reference's usage list: the bar's length is the share of
/// the time, the share is written inside it, the name next to it.
struct TrollPageShareRows: View {
    struct ShareRow: Identifiable {
        let id: Int
        /// 0…1 of the time shown.
        let share: Double
        let title: String
        let detail: String
        let isDistraction: Bool
    }

    let shareRows: [ShareRow]
    private let rowHeight: CGFloat = 32
    private let rowSpacing: CGFloat = 10
    private let shortestBarWidth: CGFloat = 50

    var body: some View {
        GeometryReader { rowsGeometry in
            let longestBarWidth = max(shortestBarWidth, rowsGeometry.size.width * 0.48)
            VStack(alignment: .leading, spacing: rowSpacing) {
                ForEach(shareRows) { shareRow in
                    HStack(spacing: 12) {
                        Text("\(Int((shareRow.share * 100).rounded()))%")
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .foregroundColor(Color.white)
                            .padding(.leading, 10)
                            .frame(width: max(shortestBarWidth, longestBarWidth * CGFloat(shareRow.share)), height: rowHeight, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(shareRow.isDistraction ? TrollCarePage.distractionBar : TrollCarePage.accent)
                            )
                        VStack(alignment: .leading, spacing: 1) {
                            Text(shareRow.title.uppercased())
                                .font(.system(size: 12, weight: .semibold))
                                .tracking(0.6)
                                .foregroundColor(TrollCarePage.textPrimary)
                                .lineLimit(1)
                            Text(shareRow.detail)
                                .font(.system(size: 11))
                                .foregroundColor(shareRow.isDistraction ? TrollCarePage.danger : TrollCarePage.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(height: rowHeight)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .frame(height: CGFloat(shareRows.count) * rowHeight + CGFloat(max(0, shareRows.count - 1)) * rowSpacing)
    }
}

/// Days as squares — weeks left to right, weekdays top to bottom, like the
/// grid in the reference. Darker = more time at the Mac. Days after today
/// are left out; days with nothing recorded stay pale.
struct TrollPageDayGrid: View {
    let historyDays: [TrollCareDayHistory.Day]
    let today: Date
    var calendar = Calendar.current

    private let squareSide: CGFloat = 15
    private let squareSpacing: CGFloat = 4
    private let weekdayLabelWidth: CGFloat = 34
    private let monthLabelHeight: CGFloat = 18

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GeometryReader { gridGeometry in
                let columnWidth = squareSide + squareSpacing
                let weeksThatFit = Int((gridGeometry.size.width - weekdayLabelWidth + squareSpacing) / columnWidth)
                squareGrid(weekCount: max(4, min(26, weeksThatFit)))
            }
            .frame(height: monthLabelHeight + 7 * squareSide + 6 * squareSpacing)
            legend
        }
    }

    private func squareGrid(weekCount: Int) -> some View {
        let todayStart = calendar.startOfDay(for: today)
        let thisWeekStart = calendar.dateInterval(of: .weekOfYear, for: todayStart)?.start ?? todayStart
        let weekStarts = (0..<weekCount).compactMap { weekIndex in
            calendar.date(byAdding: .weekOfYear, value: weekIndex - (weekCount - 1), to: thisWeekStart)
        }
        var historyDaysByStart: [Date: TrollCareDayHistory.Day] = [:]
        for historyDay in historyDays { historyDaysByStart[calendar.startOfDay(for: historyDay.dayStart)] = historyDay }

        return HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: squareSpacing) {
                Color.clear.frame(height: monthLabelHeight - squareSpacing)
                ForEach(0..<7, id: \.self) { weekdayOffset in
                    Text(weekdayName(offsetFromFirstWeekday: weekdayOffset))
                        .font(.system(size: 10))
                        .foregroundColor(TrollCarePage.textTertiary)
                        .frame(height: squareSide)
                }
            }
            .frame(width: weekdayLabelWidth, alignment: .leading)

            HStack(alignment: .top, spacing: squareSpacing) {
                ForEach(weekStarts, id: \.self) { weekStart in
                    VStack(spacing: squareSpacing) {
                        Text(monthLabel(weekStart: weekStart, isFirstColumn: weekStart == weekStarts.first))
                            .font(.system(size: 10))
                            .foregroundColor(TrollCarePage.textTertiary)
                            .fixedSize()
                            .frame(width: squareSide, height: monthLabelHeight - squareSpacing, alignment: .bottomLeading)
                        ForEach(0..<7, id: \.self) { weekdayOffset in
                            daySquare(
                                dayStart: calendar.date(byAdding: .day, value: weekdayOffset, to: weekStart) ?? weekStart,
                                todayStart: todayStart,
                                historyDaysByStart: historyDaysByStart
                            )
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func daySquare(dayStart: Date, todayStart: Date, historyDaysByStart: [Date: TrollCareDayHistory.Day]) -> some View {
        let squareShape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        if dayStart > todayStart {
            Color.clear.frame(width: squareSide, height: squareSide)
        } else {
            let historyDay = historyDaysByStart[dayStart]
            let squareLevel = TrollCareDayHistory.level(deskMinutes: historyDay?.deskMinutes ?? 0)
            let dayText = dayStart.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
            squareShape
                .fill(squareLevel == 0 ? TrollCarePage.track : TrollCarePage.dayLevelColors[squareLevel - 1])
                .overlay(squareShape.strokeBorder(dayStart == todayStart ? TrollCarePage.textPrimary : Color.clear, lineWidth: 1.5))
                .frame(width: squareSide, height: squareSide)
                .help("\(dayText) — \(historyDay.map(TrollCareDayHistory.factsText) ?? "nothing recorded")")
                .accessibilityLabel("\(dayText): \(historyDay.map(TrollCareDayHistory.factsText) ?? "nothing recorded")")
        }
    }

    private var legend: some View {
        HStack(spacing: 6) {
            Text("Less")
                .font(.system(size: 11))
                .foregroundColor(TrollCarePage.textTertiary)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(TrollCarePage.track)
                .frame(width: 12, height: 12)
            ForEach(Array(TrollCarePage.dayLevelColors.enumerated()), id: \.offset) { _, levelColor in
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(levelColor)
                    .frame(width: 12, height: 12)
            }
            Text("More")
                .font(.system(size: 11))
                .foregroundColor(TrollCarePage.textTertiary)
                .help("Time at the Mac: under 1 h, 1–3 h, 3–6 h, 6 h or more")
            Spacer(minLength: 8)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .strokeBorder(TrollCarePage.textPrimary, lineWidth: 1.5)
                .frame(width: 12, height: 12)
            Text("Today")
                .font(.system(size: 11))
                .foregroundColor(TrollCarePage.textTertiary)
        }
    }

    private func weekdayName(offsetFromFirstWeekday: Int) -> String {
        let weekdaySymbols = calendar.shortWeekdaySymbols
        return weekdaySymbols[(calendar.firstWeekday - 1 + offsetFromFirstWeekday) % 7]
    }

    /// The month's name above the first week that holds its 1st day (and above the first column).
    private func monthLabel(weekStart: Date, isFirstColumn: Bool) -> String {
        let monthFormat = Date.FormatStyle.dateTime.month(.abbreviated)
        if isFirstColumn { return weekStart.formatted(monthFormat) }
        for dayOffset in 0..<7 {
            guard let weekDay = calendar.date(byAdding: .day, value: dayOffset, to: weekStart) else { continue }
            if calendar.component(.day, from: weekDay) == 1 { return weekDay.formatted(monthFormat) }
        }
        return ""
    }
}
