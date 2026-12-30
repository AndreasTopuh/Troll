//
//  TrollCareHUDComponents.swift
//  leanring-buddy
//
//  Building blocks of the Troll Care Camera page — the HUD (Apple Vision
//  Pro × heads-up display look the user asked for): colours, glass panels,
//  rings, metric rows, the face-tracking overlay and the top bar. The light
//  pages (Home, Analysis, Settings) use TrollCarePageComponents.swift.
//
//  Everything drawn over the camera comes from real detection data
//  (TrollFaceTrackingModel): the brackets are Vision's face box, the mesh is
//  Vision's landmark outlines, the eye rings are its pupils. With no face
//  there is nothing to draw, and the overlay says so.
//

import SwiftUI

// MARK: - Look

enum TrollHUD {
    // Greys only (the user, 2026-11-16: "warnanya palet ubah jadi abu-abu",
    // everywhere). Like macOS's Graphite accent, only a warning (amber) and
    // an alarm (clay red) keep a colour.
    static let background = Color(red: 0.078, green: 0.078, blue: 0.086)        // #141416
    /// The accent: a light grey for rings, lines, status text and tracking.
    static let accent = Color(red: 0.820, green: 0.820, blue: 0.839)            // #D1D1D6
    static let accentDim = Color(red: 0.557, green: 0.557, blue: 0.576)         // #8E8E93
    static let glassBorder = Color.white.opacity(0.25)
    /// A thin dark veil on the glass so white text stays readable when the
    /// camera picture behind a panel is bright. Kept light: the picture
    /// must still show through.
    static let glassTint = Color(red: 0.047, green: 0.047, blue: 0.051).opacity(0.45)
    /// "Good" is not a colour any more: the same light grey as the accent.
    static let success = Color(red: 0.820, green: 0.820, blue: 0.839)           // #D1D1D6
    static let warning = Color(red: 0.886, green: 0.753, blue: 0.502)           // #E2C080 sand
    static let danger = Color(red: 0.851, green: 0.557, blue: 0.494)            // #D98E7E clay
    static let textPrimary = Color.white
    static let textSecondary = Color(red: 0.682, green: 0.682, blue: 0.698)     // #AEAEB2
    // 0.8, not fainter: small labels sit on see-through glass now.
    static let textTertiary = Color(red: 0.682, green: 0.682, blue: 0.698).opacity(0.8)

    static func scoreColor(_ score: Int) -> Color {
        if score >= 70 { return success }
        if score >= 40 { return warning }
        return danger
    }

    static func color(for careLevel: TrollCareLevel) -> Color {
        switch careLevel {
        case .good: return success
        case .warning: return warning
        case .critical: return danger
        case .unknown: return textTertiary
        }
    }
}

/// Glass (the glassmorphism look the user asked for): the camera picture
/// shows through every panel, blurred. On macOS 26 and later this is the
/// system's own Liquid Glass; older systems get a frosted material with a
/// light edge. No coloured glow.
struct TrollGlassBackground: ViewModifier {
    var cornerRadius: CGFloat = 26
    /// An accent button lying ON a glass panel. It is a see-through light
    /// fill, not a second sheet of glass: glass cannot look through glass.
    var isSelected = false

    func body(content: Content) -> some View {
        let panelShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if isSelected {
            content
                .background(panelShape.fill(Color.white.opacity(0.22)))
                .overlay(panelShape.strokeBorder(Color.white.opacity(0.30), lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            content
                .background(panelShape.fill(TrollHUD.glassTint))
                .glassEffect(.regular, in: panelShape)
        } else {
            content
                .background(
                    ZStack {
                        panelShape.fill(.ultraThinMaterial)
                        panelShape.fill(TrollHUD.glassTint)
                    }
                )
                .overlay(
                    panelShape.strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.38), Color.white.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
                )
                .shadow(color: Color.black.opacity(0.25), radius: 16, x: 0, y: 8)
        }
    }
}

extension View {
    func trollGlass(cornerRadius: CGFloat = 26, isSelected: Bool = false) -> some View {
        modifier(TrollGlassBackground(cornerRadius: cornerRadius, isSelected: isSelected))
    }
}

/// A floating HUD panel with an optional small title row.
struct TrollHUDPanel<PanelContent: View>: View {
    var title: String? = nil
    var systemIconName: String? = nil
    @ViewBuilder let content: () -> PanelContent

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                HStack(spacing: 8) {
                    if let systemIconName {
                        Image(systemName: systemIconName)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(TrollHUD.textPrimary)
                    }
                    Text(title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(TrollHUD.textPrimary)
                }
            }
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .trollGlass()
    }
}

struct TrollHUDRing: View {
    let progress: Double
    let color: Color
    var lineWidth: CGFloat = 10

    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.10), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: CGFloat(max(0, min(1, progress))))
                .stroke(color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: color.opacity(0.65), radius: 6)
                .animation(.easeOut(duration: 0.5), value: progress)
        }
    }
}

/// "Eyes (Camera)   82 %" with a thin coloured bar underneath.
struct TrollHUDMetricRow: View {
    let systemIconName: String
    let title: String
    /// nil = not measured right now (camera off): shown as "—", no bar.
    let score: Int?
    var detail: String? = nil
    /// False for things where a high number is bad (scattered, stuck).
    var isHigherBetter = true

    private var scoreColor: Color? {
        score.map { isHigherBetter ? TrollHUD.scoreColor($0) : TrollHUD.scoreColor(100 - $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 9) {
                Image(systemName: systemIconName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(TrollHUD.textSecondary)
                    .frame(width: 20)
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(TrollHUD.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let detail {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundColor(TrollHUD.textTertiary)
                        .lineLimit(1)
                }
                Text(score.map { "\($0)%" } ?? "—")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundColor(scoreColor ?? TrollHUD.textTertiary)
                    .frame(minWidth: 40, alignment: .trailing)
            }
            GeometryReader { barGeometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.08))
                    Capsule()
                        .fill(scoreColor ?? Color.clear)
                        .frame(width: barGeometry.size.width * CGFloat(score ?? 0) / 100)
                        .animation(.easeOut(duration: 0.4), value: score)
                }
            }
            .frame(height: 3)
        }
    }
}

/// "Posture   Good" in its own small glass capsule.
struct TrollHUDStatusRow: View {
    let systemIconName: String
    let title: String
    let valueText: String
    let careLevel: TrollCareLevel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemIconName)
                .font(.system(size: 14, weight: .regular))
                .foregroundColor(TrollHUD.textPrimary)
                .frame(width: 22)
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(TrollHUD.textPrimary)
            Spacer(minLength: 8)
            Text(valueText)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(TrollHUD.color(for: careLevel))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Capsule().fill(Color.white.opacity(0.05)))
        .overlay(Capsule().strokeBorder(TrollHUD.glassBorder.opacity(0.6), lineWidth: 1))
    }
}

// MARK: - Face tracking over the camera

/// Four rounded corners around the detected face.
struct TrollCornerBrackets: Shape {
    var cornerLength: CGFloat = 26
    var cornerRadius: CGFloat = 10

    func path(in rect: CGRect) -> Path {
        var bracketsPath = Path()
        let length = min(cornerLength, rect.width / 3, rect.height / 3)
        let radius = min(cornerRadius, length / 2)
        // top-left
        bracketsPath.move(to: CGPoint(x: rect.minX, y: rect.minY + length))
        bracketsPath.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        bracketsPath.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        bracketsPath.addLine(to: CGPoint(x: rect.minX + length, y: rect.minY))
        // top-right
        bracketsPath.move(to: CGPoint(x: rect.maxX - length, y: rect.minY))
        bracketsPath.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        bracketsPath.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius), control: CGPoint(x: rect.maxX, y: rect.minY))
        bracketsPath.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + length))
        // bottom-right
        bracketsPath.move(to: CGPoint(x: rect.maxX, y: rect.maxY - length))
        bracketsPath.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        bracketsPath.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        bracketsPath.addLine(to: CGPoint(x: rect.maxX - length, y: rect.maxY))
        // bottom-left
        bracketsPath.move(to: CGPoint(x: rect.minX + length, y: rect.maxY))
        bracketsPath.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        bracketsPath.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - radius), control: CGPoint(x: rect.minX, y: rect.maxY))
        bracketsPath.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - length))
        return bracketsPath
    }
}

struct TrollFaceTrackingOverlay: View {
    @ObservedObject var faceTrackingModel: TrollFaceTrackingModel
    let isMirrored: Bool
    let isCameraRunning: Bool
    @State private var isScanLineAtBottom = false

    var body: some View {
        GeometryReader { overlayGeometry in
            ZStack {
                // The body pose (Vision, ~3 a second) under the face mesh.
                if let bodyReading = faceTrackingModel.body {
                    Canvas { canvasContext, canvasSize in
                        drawBody(bodyReading, in: &canvasContext, viewSize: canvasSize)
                    }
                }
                if let tracking = faceTrackingModel.tracking, tracking.isFaceVisible, let faceBox = tracking.faceBoxFromTopLeft {
                    trackedFace(tracking: tracking, faceBox: faceBox, viewSize: overlayGeometry.size)
                } else if isCameraRunning {
                    noFaceWarning
                        .position(x: overlayGeometry.size.width / 2, y: overlayGeometry.size.height / 2)
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear { isScanLineAtBottom = true }
    }

    private func trackedFace(tracking: TrollFaceTrackingModel.Tracking, faceBox: CGRect, viewSize: CGSize) -> some View {
        let faceRect = TrollCameraOverlayGeometry.viewRect(
            forNormalizedImageRect: faceBox,
            imageAspectRatio: tracking.imageAspectRatio,
            viewSize: viewSize,
            isMirrored: isMirrored
        )
        let bracketRect = faceRect.insetBy(dx: -faceRect.width * 0.14, dy: -faceRect.height * 0.18)
        let trackingColor = tracking.areEyesOpen ? TrollHUD.accent : TrollHUD.warning
        return ZStack {
            // Mesh and eye rings: Vision's own landmark points.
            Canvas { canvasContext, canvasSize in
                drawMesh(tracking: tracking, in: &canvasContext, viewSize: canvasSize, color: trackingColor, faceWidth: faceRect.width)
            }
            // Targeting arcs around the face.
            Circle()
                .trim(from: 0.56, to: 0.70)
                .stroke(trackingColor.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(width: bracketRect.height * 1.75, height: bracketRect.height * 1.75)
                .position(x: bracketRect.midX, y: bracketRect.midY)
            Circle()
                .trim(from: 0.80, to: 0.94)
                .stroke(trackingColor.opacity(0.55), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                .frame(width: bracketRect.height * 1.75, height: bracketRect.height * 1.75)
                .position(x: bracketRect.midX, y: bracketRect.midY)
            Circle()
                .trim(from: 0.60, to: 0.90)
                .stroke(trackingColor.opacity(0.18), style: StrokeStyle(lineWidth: 1, dash: [2, 6]))
                .frame(width: bracketRect.height * 1.95, height: bracketRect.height * 1.95)
                .position(x: bracketRect.midX, y: bracketRect.midY)

            TrollCornerBrackets(cornerLength: bracketRect.width * 0.16, cornerRadius: 10)
                .stroke(trackingColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .shadow(color: trackingColor.opacity(0.9), radius: 6)
                .frame(width: bracketRect.width, height: bracketRect.height)
                .position(x: bracketRect.midX, y: bracketRect.midY)
                .animation(.linear(duration: 0.14), value: bracketRect)

            // Scan line travelling over the tracked face.
            Rectangle()
                .fill(LinearGradient(colors: [.clear, trackingColor.opacity(0.75), .clear], startPoint: .leading, endPoint: .trailing))
                .frame(width: bracketRect.width * 0.92, height: 1.5)
                .shadow(color: trackingColor, radius: 5)
                .position(x: bracketRect.midX, y: isScanLineAtBottom ? bracketRect.maxY - 6 : bracketRect.minY + 6)
                .animation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true), value: isScanLineAtBottom)

            Image(systemName: "arrowtriangle.down.fill")
                .font(.system(size: 11))
                .foregroundColor(trackingColor)
                .shadow(color: trackingColor, radius: 4)
                .position(x: bracketRect.midX, y: bracketRect.minY - bracketRect.height * 0.30)

            Text(trackingCaption(tracking))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundColor(trackingColor.opacity(0.95))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.black.opacity(0.45)))
                .position(x: bracketRect.midX, y: bracketRect.maxY + 16)
        }
    }

    private func trackingCaption(_ tracking: TrollFaceTrackingModel.Tracking) -> String {
        var captionParts = [tracking.areEyesOpen ? "FACE LOCK" : "EYES CLOSED \(String(format: "%.1f", tracking.eyesClosedSeconds))s"]
        if let yawDegrees = tracking.headYawDegrees { captionParts.append("YAW \(yawDegrees)°") }
        if let pitchDegrees = tracking.headPitchDegrees { captionParts.append("PITCH \(pitchDegrees)°") }
        if let rollDegrees = tracking.headRollDegrees { captionParts.append("ROLL \(rollDegrees)°") }
        return captionParts.joined(separator: " · ")
    }

    private func drawMesh(tracking: TrollFaceTrackingModel.Tracking, in canvasContext: inout GraphicsContext, viewSize: CGSize, color: Color, faceWidth: CGFloat) {
        func viewPoint(_ normalizedImagePoint: CGPoint) -> CGPoint {
            TrollCameraOverlayGeometry.viewPoint(
                forNormalizedImagePoint: normalizedImagePoint,
                imageAspectRatio: tracking.imageAspectRatio,
                viewSize: viewSize,
                isMirrored: isMirrored
            )
        }
        let outlinesByKind = Dictionary(uniqueKeysWithValues: tracking.landmarkOutlines.map { ($0.kind, $0.points.map(viewPoint)) })

        // The net: chords across the jaw line and spokes to the nose tip.
        if let jawPoints = outlinesByKind["faceContour"], jawPoints.count >= 4 {
            var netPath = Path()
            for pointIndex in 0..<(jawPoints.count / 2) {
                netPath.move(to: jawPoints[pointIndex])
                netPath.addLine(to: jawPoints[jawPoints.count - 1 - pointIndex])
            }
            if let noseTip = outlinesByKind["noseCrest"]?.last ?? outlinesByKind["nose"]?.first {
                for jawPoint in jawPoints {
                    netPath.move(to: jawPoint)
                    netPath.addLine(to: noseTip)
                }
                for browKind in ["leftEyebrow", "rightEyebrow"] {
                    for browPoint in outlinesByKind[browKind] ?? [] {
                        netPath.move(to: browPoint)
                        netPath.addLine(to: noseTip)
                    }
                }
            }
            canvasContext.stroke(netPath, with: .color(color.opacity(0.16)), lineWidth: 0.7)
        }

        // Vision's outlines and their points.
        for landmarkOutline in tracking.landmarkOutlines {
            let outlinePoints = landmarkOutline.points.map(viewPoint)
            guard let firstPoint = outlinePoints.first else { continue }
            var outlinePath = Path()
            outlinePath.move(to: firstPoint)
            for outlinePoint in outlinePoints.dropFirst() { outlinePath.addLine(to: outlinePoint) }
            if landmarkOutline.isClosed { outlinePath.closeSubpath() }
            canvasContext.stroke(outlinePath, with: .color(color.opacity(0.50)), lineWidth: 1)
            for outlinePoint in outlinePoints {
                let dotRect = CGRect(x: outlinePoint.x - 1.4, y: outlinePoint.y - 1.4, width: 2.8, height: 2.8)
                canvasContext.fill(Path(ellipseIn: dotRect), with: .color(color.opacity(0.85)))
            }
        }

        // Eye position indicators at the pupils.
        let eyeRingRadius = max(6, faceWidth * 0.045)
        for pupilPoint in tracking.pupilPoints.map(viewPoint) {
            let ringRect = CGRect(x: pupilPoint.x - eyeRingRadius, y: pupilPoint.y - eyeRingRadius, width: eyeRingRadius * 2, height: eyeRingRadius * 2)
            canvasContext.stroke(Path(ellipseIn: ringRect), with: .color(color), lineWidth: 1.4)
            var crossPath = Path()
            crossPath.move(to: CGPoint(x: pupilPoint.x - eyeRingRadius * 1.6, y: pupilPoint.y))
            crossPath.addLine(to: CGPoint(x: pupilPoint.x - eyeRingRadius * 1.1, y: pupilPoint.y))
            crossPath.move(to: CGPoint(x: pupilPoint.x + eyeRingRadius * 1.1, y: pupilPoint.y))
            crossPath.addLine(to: CGPoint(x: pupilPoint.x + eyeRingRadius * 1.6, y: pupilPoint.y))
            canvasContext.stroke(crossPath, with: .color(color.opacity(0.8)), lineWidth: 1)
        }
    }

    /// The body pose: shoulders, arms, hips and neck as thin lines with a dot
    /// per joint — green while the arms are raised; "PHONE n %" at the hands
    /// when the classifier saw one.
    private func drawBody(_ bodyReading: TrollBodyReading, in canvasContext: inout GraphicsContext, viewSize: CGSize) {
        guard let imageAspectRatio = bodyReading.imageAspectRatio else { return }
        func viewPoint(_ normalizedImagePoint: CGPoint) -> CGPoint {
            TrollCameraOverlayGeometry.viewPoint(
                forNormalizedImagePoint: normalizedImagePoint,
                imageAspectRatio: imageAspectRatio,
                viewSize: viewSize,
                isMirrored: isMirrored
            )
        }
        let bones: [(CGPoint?, CGPoint?)] = [
            (bodyReading.leftShoulder, bodyReading.rightShoulder),
            (bodyReading.leftShoulder, bodyReading.leftElbow), (bodyReading.leftElbow, bodyReading.leftWrist),
            (bodyReading.rightShoulder, bodyReading.rightElbow), (bodyReading.rightElbow, bodyReading.rightWrist),
            (bodyReading.leftShoulder, bodyReading.leftHip), (bodyReading.rightShoulder, bodyReading.rightHip),
            (bodyReading.leftHip, bodyReading.rightHip),
            (bodyReading.neck, bodyReading.nose)
        ]
        let bodyColor = TrollBodyGeometry.areArmsRaised(bodyReading) ? TrollHUD.success : TrollHUD.accent
        var bonesPath = Path()
        for (startJoint, endJoint) in bones {
            guard let startJoint, let endJoint else { continue }
            bonesPath.move(to: viewPoint(startJoint))
            bonesPath.addLine(to: viewPoint(endJoint))
        }
        canvasContext.stroke(bonesPath, with: .color(bodyColor.opacity(0.75)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        let joints = [
            bodyReading.nose, bodyReading.neck, bodyReading.leftShoulder, bodyReading.rightShoulder,
            bodyReading.leftElbow, bodyReading.rightElbow, bodyReading.leftWrist, bodyReading.rightWrist,
            bodyReading.leftHip, bodyReading.rightHip
        ].compactMap { $0 }
        for joint in joints {
            let jointPoint = viewPoint(joint)
            canvasContext.fill(Path(ellipseIn: CGRect(x: jointPoint.x - 3.5, y: jointPoint.y - 3.5, width: 7, height: 7)), with: .color(bodyColor))
        }
        if TrollPhoneEvidence.isPhoneSeen(phoneConfidence: bodyReading.phoneConfidence),
           let phoneConfidence = bodyReading.phoneConfidence,
           let leftWrist = bodyReading.leftWrist, let rightWrist = bodyReading.rightWrist {
            let handsPoint = viewPoint(CGPoint(x: (leftWrist.x + rightWrist.x) / 2, y: (leftWrist.y + rightWrist.y) / 2))
            canvasContext.draw(
                Text("PHONE \(Int((phoneConfidence * 100).rounded())) %")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(TrollHUD.warning),
                at: CGPoint(x: handsPoint.x, y: handsPoint.y - 18)
            )
        }
    }

    private var noFaceWarning: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
            Text("No face detected")
                .font(.system(size: 13, weight: .semibold))
        }
        .foregroundColor(TrollHUD.warning)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .trollGlass(cornerRadius: 20)
    }
}

// MARK: - Navigation and controls

enum TrollCareTab: String, CaseIterable, Identifiable {
    // Like Wispr Flow's window (the user's reference): a calm home page, the
    // numbers, and the camera on a page of its own — chosen in the sidebar
    // (TrollCareSidebar, TrollCarePageComponents.swift).
    case home = "Home"
    case analysis = "Analysis"
    case camera = "Camera"
    case settings = "Settings"

    var id: String { rawValue }

    var systemIconName: String {
        switch self {
        case .home: return "house"
        case .analysis: return "chart.bar.xaxis"
        case .camera: return "video"
        case .settings: return "gearshape"
        }
    }
}

/// The top of the Camera page: what Troll understands the user to be doing
/// on the left, network and battery on the right. The pages themselves are
/// chosen in the sidebar.
struct TrollHUDTopBar: View {
    let batteryPercent: Int?
    let isBatteryCharging: Bool
    let isOnline: Bool
    let usesWiFi: Bool
    /// What Troll understands the user to be doing right now ("Deep focus · 12 min").
    var careStateTitle: String? = nil
    var careStateIconName: String? = nil
    var careStateMinutes = 0

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            if let careStateTitle {
                HStack(spacing: 7) {
                    if let careStateIconName {
                        Image(systemName: careStateIconName)
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text(careStateMinutes > 0 ? "\(careStateTitle) · \(careStateMinutes) min" : careStateTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundColor(TrollHUD.accent)
                .help("What Troll understands you to be doing right now.")
                .accessibilityLabel("Status: \(careStateTitle)")
            }

            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Image(systemName: isOnline ? (usesWiFi ? "wifi" : "network") : "wifi.slash")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(isOnline ? TrollHUD.textPrimary : TrollHUD.warning)
                    .help(isOnline ? (usesWiFi ? "Online (Wi-Fi)" : "Online") : "Offline")
                if let batteryPercent {
                    Text("\(batteryPercent)%")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .foregroundColor(TrollHUD.textPrimary)
                    Image(systemName: isBatteryCharging ? "battery.100percent.bolt" : batterySymbolName(batteryPercent))
                        .font(.system(size: 17, weight: .regular))
                        .foregroundColor(batteryPercent <= 20 && !isBatteryCharging ? TrollHUD.danger : TrollHUD.textPrimary)
                }
            }
            .frame(minWidth: 220, alignment: .trailing)
        }
    }

    private func batterySymbolName(_ batteryPercent: Int) -> String {
        if batteryPercent > 87 { return "battery.100percent" }
        if batteryPercent > 62 { return "battery.75percent" }
        if batteryPercent > 37 { return "battery.50percent" }
        if batteryPercent > 12 { return "battery.25percent" }
        return "battery.0percent"
    }
}

/// Small bars: keyboard + mouse activity of the last checks.
struct TrollHUDActivityBars: View {
    let activityScores: [Int]

    var body: some View {
        GeometryReader { barsGeometry in
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(Array(activityScores.enumerated()), id: \.offset) { _, activityScore in
                    Capsule()
                        .fill(TrollHUD.accent)
                        .frame(height: max(3, barsGeometry.size.height * CGFloat(activityScore) / 100))
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }
}

/// A sparkline of scores, stretched to its own range so the shape of the
/// last minutes is visible (a range under 10 points is drawn as 10).
struct TrollHUDSparkline: Shape {
    let scores: [Int]

    func path(in rect: CGRect) -> Path {
        var sparklinePath = Path()
        guard scores.count >= 2, let lowestScore = scores.min(), let highestScore = scores.max() else { return sparklinePath }
        let shownRange = CGFloat(max(10, highestScore - lowestScore))
        let rangeMiddle = CGFloat(lowestScore + highestScore) / 2
        for (scoreIndex, score) in scores.enumerated() {
            let sparkPoint = CGPoint(
                x: rect.minX + rect.width * CGFloat(scoreIndex) / CGFloat(scores.count - 1),
                y: rect.midY - rect.height * (CGFloat(score) - rangeMiddle) / shownRange
            )
            if scoreIndex == 0 { sparklinePath.move(to: sparkPoint) } else { sparklinePath.addLine(to: sparkPoint) }
        }
        return sparklinePath
    }
}
