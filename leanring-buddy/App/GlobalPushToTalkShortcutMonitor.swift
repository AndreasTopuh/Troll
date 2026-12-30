//
//  GlobalPushToTalkShortcutMonitor.swift
//  leanring-buddy
//
//  Captures push-to-talk keyboard shortcuts while makesomething is running in the
//  background. Uses a listen-only CGEvent tap so modifier-only shortcuts like
//  ctrl + option behave more like a real system-wide voice tool.
//

import AppKit
import Combine
import CoreGraphics
import Foundation

final class GlobalPushToTalkShortcutMonitor: ObservableObject {
    let shortcutTransitionPublisher = PassthroughSubject<BuddyPushToTalkShortcut.ShortcutTransition, Never>()
    /// Fires when the USER presses Esc (Troll's own synthetic keystrokes are ignored).
    let escapeKeyPressedPublisher = PassthroughSubject<Void, Never>()

    private var globalEventTap: CFMachPort?
    private var globalEventTapRunLoopSource: CFRunLoopSource?
    /// Mutated exclusively from the CGEvent tap callback, which runs on
    /// `CFRunLoopGetMain()` and therefore always executes on the main thread.
    /// Published so the overlay can hide immediately on key release without
    /// waiting for the async dictation state pipeline to catch up.
    @Published private(set) var isShortcutCurrentlyPressed = false

    /// Counted in the event tap (main thread), taken by Troll Care every few seconds.
    private var typedKeyCountSinceLastTake = 0
    private var correctionKeyCountSinceLastTake = 0

    /// Keys and Delete presses since the last call — numbers only.
    func takeTypingCounts() -> (keystrokes: Int, corrections: Int) {
        let typingCounts = (keystrokes: typedKeyCountSinceLastTake, corrections: correctionKeyCountSinceLastTake)
        typedKeyCountSinceLastTake = 0
        correctionKeyCountSinceLastTake = 0
        return typingCounts
    }

    /// Double-tap Control → turn a Troll conversation on or off.
    private var doubleTapControlKeyDetector = DoubleTapControlKeyDetector()
    /// Fires once per Control double-tap; CompanionManager toggles the conversation.
    let conversationTogglePublisher = PassthroughSubject<Void, Never>()

    deinit {
        stop()
    }

    func start() {
        // If the event tap is already running, don't restart it.
        // Restarting resets isShortcutCurrentlyPressed, which would kill
        // the waveform overlay mid-press when the permission poller calls
        // refreshAllPermissions → start() every few seconds.
        guard globalEventTap == nil else { return }

        let monitoredEventTypes: [CGEventType] = [.flagsChanged, .keyDown, .keyUp]
        let eventMask = monitoredEventTypes.reduce(CGEventMask(0)) { currentMask, eventType in
            currentMask | (CGEventMask(1) << eventType.rawValue)
        }

        let eventTapCallback: CGEventTapCallBack = { _, eventType, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }

            let globalPushToTalkShortcutMonitor = Unmanaged<GlobalPushToTalkShortcutMonitor>
                .fromOpaque(userInfo)
                .takeUnretainedValue()

            return globalPushToTalkShortcutMonitor.handleGlobalEventTap(
                eventType: eventType,
                event: event
            )
        }

        guard let globalEventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: eventTapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            print("⚠️ Global push-to-talk: couldn't create CGEvent tap")
            return
        }

        guard let globalEventTapRunLoopSource = CFMachPortCreateRunLoopSource(
            kCFAllocatorDefault,
            globalEventTap,
            0
        ) else {
            CFMachPortInvalidate(globalEventTap)
            print("⚠️ Global push-to-talk: couldn't create event tap run loop source")
            return
        }

        self.globalEventTap = globalEventTap
        self.globalEventTapRunLoopSource = globalEventTapRunLoopSource

        CFRunLoopAddSource(CFRunLoopGetMain(), globalEventTapRunLoopSource, .commonModes)
        CGEvent.tapEnable(tap: globalEventTap, enable: true)
    }

    func stop() {
        isShortcutCurrentlyPressed = false
        doubleTapControlKeyDetector = DoubleTapControlKeyDetector()

        if let globalEventTapRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), globalEventTapRunLoopSource, .commonModes)
            self.globalEventTapRunLoopSource = nil
        }

        if let globalEventTap {
            CFMachPortInvalidate(globalEventTap)
            self.globalEventTap = nil
        }
    }

    private func handleGlobalEventTap(
        eventType: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
            if let globalEventTap {
                CGEvent.tapEnable(tap: globalEventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        let eventKeyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let shortcutTransition = BuddyPushToTalkShortcut.shortcutTransition(
            for: eventType,
            keyCode: eventKeyCode,
            modifierFlagsRawValue: event.flags.rawValue,
            wasShortcutPreviouslyPressed: isShortcutCurrentlyPressed
        )

        switch shortcutTransition {
        case .none:
            break
        case .pressed:
            isShortcutCurrentlyPressed = true
            shortcutTransitionPublisher.send(.pressed)
        case .released:
            isShortcutCurrentlyPressed = false
            shortcutTransitionPublisher.send(.released)
        }

        handleDoubleTapControlHandsFreeMode(eventType: eventType, event: event)

        return Unmanaged.passUnretained(event)
    }

    private func handleDoubleTapControlHandsFreeMode(eventType: CGEventType, event: CGEvent) {
        switch eventType {
        case .flagsChanged:
            let currentModifierFlags = event.flags
            let otherModifierFlags: CGEventFlags = [.maskShift, .maskAlternate, .maskCommand]
            let didCompleteDoubleTap = doubleTapControlKeyDetector.handleModifierFlagsChanged(
                isControlKeyDown: currentModifierFlags.contains(.maskControl),
                isAnyOtherModifierKeyDown: !currentModifierFlags.intersection(otherModifierFlags).isEmpty,
                timestamp: ProcessInfo.processInfo.systemUptime
            )
            if didCompleteDoubleTap {
                print("🎙️ Control double-tap → toggle Troll conversation")
                conversationTogglePublisher.send(())
            }
        case .keyDown:
            doubleTapControlKeyDetector.handleNonModifierKeyDown()
            let escapeKeyCode: Int64 = 53
            let isPostedByTroll = event.getIntegerValueField(.eventSourceUserData) == ComputerActionExecutor.syntheticEventMarker
            // Troll Care's typing sign: how MANY keys the user pressed and how
            // many of them were Delete — never which keys. Shortcuts, held-down
            // repeats and Troll's own typing are not counted.
            if !isPostedByTroll,
               event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
               event.flags.intersection([.maskCommand, .maskControl]).isEmpty {
                typedKeyCountSinceLastTake += 1
                let deleteKeyCode: Int64 = 51
                let forwardDeleteKeyCode: Int64 = 117
                let pressedKeyCode = event.getIntegerValueField(.keyboardEventKeycode)
                if pressedKeyCode == deleteKeyCode || pressedKeyCode == forwardDeleteKeyCode {
                    correctionKeyCountSinceLastTake += 1
                }
            }
            if event.getIntegerValueField(.keyboardEventKeycode) == escapeKeyCode && !isPostedByTroll {
                escapeKeyPressedPublisher.send(())
            }
        default:
            break
        }
    }
}
