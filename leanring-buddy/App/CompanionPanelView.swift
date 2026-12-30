//
//  CompanionPanelView.swift
//  leanring-buddy
//
//  The SwiftUI content hosted inside the menu bar panel. Shows the companion
//  voice status, push-to-talk shortcut, and quick settings. Designed to feel
//  like Loom's recording panel — dark, rounded, minimal, and special.
//

import AVFoundation
import SwiftUI

struct CompanionPanelView: View {
    @ObservedObject var companionManager: CompanionManager
    @State private var emailInput: String = ""
    /// Troll's own learning loop (see Agent/TrollSelfReviewRunner.swift).
    @AppStorage(TrollSelfReviewRunner.isEnabledDefaultsKey) private var isSelfImprovementEnabled = true
    /// Read from disk when the panel appears (not on every redraw).
    @State private var learnedSummaryText = ""
    /// Break reminders and the tiredness camera (Wellbeing/).
    @ObservedObject private var wellbeingMonitor = TrollWellbeingMonitor.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            panelHeader
            panelDivider

            // Setup text and permission rows only while something is missing.
            if !(companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted) {
                permissionsCopySection
                    .padding(.top, 14)
                    .padding(.horizontal, 16)

                if !companionManager.allPermissionsGranted {
                    settingsSection
                        .padding(.top, 14)
                        .padding(.horizontal, 16)
                }

                if !companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
                    startButton
                        .padding(.top, 14)
                        .padding(.horizontal, 16)
                }

                panelDivider
                    .padding(.top, 14)
            }

            brainModeSection
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

            panelDivider

            switchesSection
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

            panelDivider

            footerSection
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
        }
        .frame(width: 340)
        .background(panelBackground)
        .onAppear { refreshLearnedSummary() }
    }

    private var panelDivider: some View {
        Rectangle()
            .fill(TrollBrand.hairline)
            .frame(height: 1)
    }

    // MARK: - Header

    private var panelHeader: some View {
        TrollPanelHeaderView(
            statusText: statusText,
            statusColor: statusDotColor,
            hintText: "Say \"Hi Troll\" or double-tap Control to talk. Double-tap again to stop.",
            onClose: { NotificationCenter.default.post(name: .trollDismissPanel, object: nil) }
        )
    }

    // MARK: - Brain (which models listen, talk and do the work)

    private static let brainModeOptions: [TrollChoiceOption] = [
        TrollChoiceOption(
            id: TrollBrainMode.realtime.rawValue, systemIconName: "bolt.fill", title: "Realtime", subtitle: "Cloud brain",
            explanation: "Talks back instantly (Gemini Live); Claude does the work on your Mac."
        ),
        TrollChoiceOption(
            id: TrollBrainMode.realtimeLocal.rawValue, systemIconName: "bolt.circle", title: "Realtime", subtitle: "Local Qwen",
            explanation: "Talks back instantly (Gemini Live); the work is done by Qwen on this Mac, free."
        ),
        TrollChoiceOption(
            id: TrollBrainMode.cloud.rawValue, systemIconName: "cloud.fill", title: "Cloud", subtitle: "Claude only",
            explanation: "You speak, Claude thinks and works, Troll reads the answer aloud."
        ),
        TrollChoiceOption(
            id: TrollBrainMode.local.rawValue, systemIconName: "desktopcomputer", title: "Local", subtitle: "Qwen, offline",
            explanation: "Everything runs on this Mac with Ollama. Private and free, but slower."
        )
    ]

    private var brainModeSection: some View {
        TrollChoiceGrid(
            sectionTitle: "Brain",
            options: Self.brainModeOptions,
            selectedOptionID: companionManager.brainMode.rawValue,
            onSelect: { selectedOptionID in
                guard let selectedBrainMode = TrollBrainMode(rawValue: selectedOptionID) else { return }
                companionManager.setBrainMode(selectedBrainMode)
            }
        )
    }

    // MARK: - Switches

    private var switchesSection: some View {
        VStack(spacing: 0) {
            TrollToggleRow(
                systemIconName: companionManager.isWakeWordEnabled ? "ear.fill" : "ear",
                title: "\"Hi Troll\" wake word",
                subtitle: companionManager.isWakeWordEnabled ? "Always listening for the phrase" : "Off — double-tap Control to talk",
                isOn: Binding(
                    get: { companionManager.isWakeWordEnabled },
                    set: { companionManager.setWakeWordEnabled($0) }
                )
            )
            if companionManager.isHermesBrainInstalled {
                TrollToggleRow(
                    systemIconName: "brain.head.profile",
                    title: "Hermes brain",
                    subtitle: companionManager.isHermesBrainEnabled ? "Hermes Agent thinks, Troll's tools act" : "Off — Troll's own agent thinks",
                    isOn: Binding(
                        get: { companionManager.isHermesBrainEnabled },
                        set: { companionManager.setHermesBrainEnabled($0) }
                    )
                )
                TrollToggleRow(
                    systemIconName: "paperplane",
                    title: "Hermes can use Troll",
                    subtitle: companionManager.isHermesToolBridgeEnabled ? "Telegram → Hermes → Troll's tools on this Mac" : "Off — Hermes can't control this Mac",
                    isOn: Binding(
                        get: { companionManager.isHermesToolBridgeEnabled },
                        set: { companionManager.setHermesToolBridgeEnabled($0) }
                    )
                )
            }
            TrollToggleRow(
                systemIconName: "sparkles",
                title: "Learn from finished tasks",
                subtitle: learnedSummaryText.isEmpty ? "Saves skills and facts after real tasks" : learnedSummaryText,
                isOn: $isSelfImprovementEnabled
            )
            TrollToggleRow(
                systemIconName: "figure.stand",
                title: "Break reminders",
                subtitle: wellbeingMonitor.areRemindersEnabled ? wellbeingMonitor.panelStatusText : "Off — Troll won't suggest breaks",
                isOn: Binding(
                    get: { wellbeingMonitor.areRemindersEnabled },
                    set: { wellbeingMonitor.setRemindersEnabled($0) }
                )
            )
            // The camera only adds eyes to the reminders, so it hides with them.
            if wellbeingMonitor.areRemindersEnabled {
                TrollToggleRow(
                    systemIconName: wellbeingMonitor.isCameraEnabled ? "eye.fill" : "eye",
                    title: "Notice tiredness (camera)",
                    subtitle: wellbeingMonitor.cameraStatusText,
                    isOn: Binding(
                        get: { wellbeingMonitor.isCameraEnabled },
                        set: { wellbeingMonitor.setCameraEnabled($0) }
                    )
                )
            }
            openTrollCareButton
                .padding(.top, 4)
                .padding(.bottom, 2)
        }
    }

    /// Opens the Troll Care window (live eyes, focus, screen time, log).
    private var openTrollCareButton: some View {
        Button(action: {
            TrollCareWindowController.shared.show()
        }) {
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 11, weight: .semibold))
                Text("Open Troll Care")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundColor(TrollBrand.accent)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.white.opacity(0.08)))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    /// "10 skills · 4 memories" — what Troll knows right now.
    private func refreshLearnedSummary() {
        let skillCount = TrollSkills.allSkills().count
        let memoryCount = TrollBoundedMemory.user.entries().count + TrollBoundedMemory.mac.entries().count
        learnedSummaryText = "\(skillCount) skill\(skillCount == 1 ? "" : "s") · \(memoryCount) memor\(memoryCount == 1 ? "y" : "ies")"
    }

    // MARK: - Permissions Copy

    @ViewBuilder
    private var permissionsCopySection: some View {
        if companionManager.allPermissionsGranted && !companionManager.hasSubmittedEmail {
            VStack(alignment: .leading, spacing: 4) {
                Text("Drop your email to get started.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
                Text("If I keep building this, I'll keep you in the loop.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if companionManager.allPermissionsGranted {
            Text("You're all set. Hit Start to use Troll.")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if companionManager.hasCompletedOnboarding {
            // Permissions were revoked after onboarding — tell user to re-grant
            VStack(alignment: .leading, spacing: 6) {
                Text("Permissions needed")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(DS.Colors.textSecondary)

                Text("Some permissions were revoked. Grant all four below to keep using Troll.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Troll — your AI assistant for this Mac.")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(DS.Colors.textSecondary)

                Text("Talk to it, and it opens apps and types for you. The AI runs on this Mac with Ollama.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("Troll only looks at your screen while working on something you asked, and asks before anything risky.")
                    .font(.system(size: 11))
                    .foregroundColor(DS.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Email + Start Button

    @ViewBuilder
    private var startButton: some View {
        if !companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted {
            if !companionManager.hasSubmittedEmail {
                VStack(spacing: 8) {
                    TextField("Enter your email", text: $emailInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .foregroundColor(DS.Colors.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                                .fill(Color.white.opacity(0.08))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                                .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
                        )

                    Button(action: {
                        companionManager.submitEmail(emailInput)
                    }) {
                        Text("Submit")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(DS.Colors.textOnAccent)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: DS.CornerRadius.large, style: .continuous)
                                    .fill(emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                          ? DS.Colors.accent.opacity(0.4)
                                          : DS.Colors.accent)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                    .disabled(emailInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } else {
                Button(action: {
                    companionManager.triggerOnboarding()
                }) {
                    Text("Start")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.large, style: .continuous)
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
    }

    // MARK: - Permissions

    private var settingsSection: some View {
        VStack(spacing: 2) {
            Text("PERMISSIONS")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundColor(DS.Colors.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)

            microphonePermissionRow

            accessibilityPermissionRow

            screenRecordingPermissionRow

            if companionManager.hasScreenRecordingPermission {
                screenContentPermissionRow
            }

        }
    }

    private var accessibilityPermissionRow: some View {
        let isGranted = companionManager.hasAccessibilityPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Accessibility")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                HStack(spacing: 6) {
                    Button(action: {
                        // Triggers the system accessibility prompt (AXIsProcessTrustedWithOptions)
                        // on first attempt, then opens System Settings on subsequent attempts.
                        WindowPositionManager.requestAccessibilityPermission()
                    }) {
                        Text("Grant")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(DS.Colors.textOnAccent)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(DS.Colors.accent)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()

                    Button(action: {
                        // Reveals the app in Finder so the user can drag it into
                        // the Accessibility list if it doesn't appear automatically
                        // (common with unsigned dev builds).
                        WindowPositionManager.revealAppInFinder()
                        WindowPositionManager.openAccessibilitySettings()
                    }) {
                        Text("Find App")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(DS.Colors.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.8)
                            )
                    }
                    .buttonStyle(.plain)
                    .pointerCursor()
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var screenRecordingPermissionRow: some View {
        let isGranted = companionManager.hasScreenRecordingPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.dashed.badge.record")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Screen Recording")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)

                    Text(isGranted
                         ? "Only takes a screenshot when you use the hotkey"
                         : "Quit and reopen after granting")
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                }
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    // Triggers the native macOS screen recording prompt on first
                    // attempt (auto-adds app to the list), then opens System Settings
                    // on subsequent attempts.
                    WindowPositionManager.requestScreenRecordingPermission()
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private var screenContentPermissionRow: some View {
        let isGranted = companionManager.hasScreenContentPermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "eye")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Screen Content")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    companionManager.requestScreenContentPermission()
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private var microphonePermissionRow: some View {
        let isGranted = companionManager.hasMicrophonePermission
        return HStack {
            HStack(spacing: 8) {
                Image(systemName: "mic")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text("Microphone")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    // Triggers the native macOS microphone permission dialog on
                    // first attempt. If already denied, opens System Settings.
                    let status = AVCaptureDevice.authorizationStatus(for: .audio)
                    if status == .notDetermined {
                        AVCaptureDevice.requestAccess(for: .audio) { _ in }
                    } else {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }

    private func permissionRow(
        label: String,
        iconName: String,
        isGranted: Bool,
        settingsURL: String
    ) -> some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(isGranted ? DS.Colors.textTertiary : DS.Colors.warning)
                    .frame(width: 16)

                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            if isGranted {
                HStack(spacing: 4) {
                    Circle()
                        .fill(DS.Colors.success)
                        .frame(width: 6, height: 6)
                    Text("Granted")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(DS.Colors.success)
                }
            } else {
                Button(action: {
                    if let url = URL(string: settingsURL) {
                        NSWorkspace.shared.open(url)
                    }
                }) {
                    Text("Grant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(DS.Colors.textOnAccent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(
                            Capsule()
                                .fill(DS.Colors.accent)
                        )
                }
                .buttonStyle(.plain)
                .pointerCursor()
            }
        }
        .padding(.vertical, 6)
    }



    private var speechToTextProviderRow: some View {
        HStack {
            HStack(spacing: 8) {
                Image(systemName: "mic.badge.waveform")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(DS.Colors.textTertiary)
                    .frame(width: 16)

                Text("Speech to Text")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(DS.Colors.textSecondary)
            }

            Spacer()

            Text(companionManager.buddyDictationManager.transcriptionProviderDisplayName)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textTertiary)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Model Picker

    private var modelPickerRow: some View {
        HStack {
            Text("Model")
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)

            Spacer()

            HStack(spacing: 0) {
                modelOptionButton(label: "Sonnet", modelID: "claude-sonnet-4-6")
                modelOptionButton(label: "Opus", modelID: "claude-opus-4-6")
            }
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.white.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(DS.Colors.borderSubtle, lineWidth: 0.5)
            )
        }
        .padding(.vertical, 4)
    }

    private func modelOptionButton(label: String, modelID: String) -> some View {
        let isSelected = companionManager.selectedModel == modelID
        return Button(action: {
            companionManager.setSelectedModel(modelID)
        }) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(isSelected ? DS.Colors.textPrimary : DS.Colors.textTertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isSelected ? Color.white.opacity(0.1) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .pointerCursor()
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            Text(String(format: "Spent today ≈ $%.2f", TrollSpendTracker.todaysSpendInDollars()))
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(TrollBrand.textTertiary)

            Spacer()

            Button(action: {
                NSApp.terminate(nil)
            }) {
                HStack(spacing: 5) {
                    Image(systemName: "power")
                        .font(.system(size: 10, weight: .bold))
                    Text("Quit Troll")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(TrollBrand.textSecondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.07)))
            }
            .buttonStyle(.plain)
            .pointerCursor()
        }
    }

    // MARK: - Visual Helpers

    /// Glass, like Troll Care and the pill: the desktop shows through, blurred.
    private var panelBackground: some View {
        let panelShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Group {
            if #available(macOS 26.0, *) {
                panelShape
                    .fill(TrollBrand.panelGlassTint)
                    .glassEffect(.regular, in: panelShape)
            } else {
                ZStack {
                    panelShape.fill(.ultraThinMaterial)
                    panelShape.fill(TrollBrand.panelGlassTint)
                }
            }
        }
        .overlay(panelShape.stroke(TrollBrand.hairline, lineWidth: 1))
        .shadow(color: Color.black.opacity(0.35), radius: 20, x: 0, y: 10)
        .environment(\.colorScheme, .dark)
    }

    private var statusDotColor: Color {
        if !companionManager.isOverlayVisible {
            return DS.Colors.textTertiary
        }
        switch companionManager.voiceState {
        // Greys only: brightest while listening.
        case .idle:
            return TrollBrand.accent
        case .listening:
            return TrollBrand.textPrimary
        case .processing, .responding:
            return TrollBrand.switchOnTrack
        }
    }

    private var statusText: String {
        if !companionManager.hasCompletedOnboarding || !companionManager.allPermissionsGranted {
            return "Setup"
        }
        if !companionManager.isOverlayVisible {
            return "Ready"
        }
        switch companionManager.voiceState {
        case .idle:
            return "Active"
        case .listening:
            return "Listening"
        case .processing:
            return "Processing"
        case .responding:
            return "Responding"
        }
    }

}
