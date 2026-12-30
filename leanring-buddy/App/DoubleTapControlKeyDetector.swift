//
//  DoubleTapControlKeyDetector.swift
//  leanring-buddy
//
//  Double-tap Control turns a Troll conversation on; double-tap again turns
//  it off. Pure state machine (no timers, no AppKit) so it can be unit tested;
//  GlobalPushToTalkShortcutMonitor feeds it keyboard events.
//
//  State table:
//    clean quick Control tap                          → remember tap time
//    2nd clean tap starting within the gap            → DOUBLE TAP (toggle)
//    Control used with another key/modifier, held too long,
//    or a key typed between the taps                  → not a tap, forget pending tap
//

import Foundation

struct DoubleTapControlKeyDetector {
    /// A press counts as a "tap" only if released faster than this.
    static let maximumTapHoldDurationInSeconds: TimeInterval = 0.35
    /// The second tap must start within this time after the first tap ends.
    static let maximumGapBetweenTapsInSeconds: TimeInterval = 0.45

    /// When Control went down, while it is currently down.
    private var controlKeyDownTimestamp: TimeInterval?
    /// Set when another key or modifier is used while Control is down
    /// (ctrl+c, ctrl+option, ...), which disqualifies this press as a tap.
    private var isCurrentControlPressDisqualified = false
    /// When the previous clean tap finished, waiting for the second tap.
    private var previousTapEndTimestamp: TimeInterval?

    /// Call for every modifier-flags change. Returns true exactly when a
    /// double tap completes (on the release of the second tap).
    mutating func handleModifierFlagsChanged(
        isControlKeyDown: Bool,
        isAnyOtherModifierKeyDown: Bool,
        timestamp: TimeInterval
    ) -> Bool {
        if isControlKeyDown {
            if controlKeyDownTimestamp == nil {
                controlKeyDownTimestamp = timestamp
                isCurrentControlPressDisqualified = isAnyOtherModifierKeyDown
            } else if isAnyOtherModifierKeyDown {
                isCurrentControlPressDisqualified = true
            }
            return false
        }

        // Control is up now. If it wasn't down before, this change is about
        // some other modifier and has nothing to do with us.
        guard let controlKeyDownTimestamp else { return false }
        self.controlKeyDownTimestamp = nil

        let controlHoldDuration = timestamp - controlKeyDownTimestamp
        let wasCleanTap = !isCurrentControlPressDisqualified
            && !isAnyOtherModifierKeyDown
            && controlHoldDuration <= Self.maximumTapHoldDurationInSeconds
        isCurrentControlPressDisqualified = false

        guard wasCleanTap else {
            previousTapEndTimestamp = nil
            return false
        }

        if let previousTapEndTimestamp,
           controlKeyDownTimestamp - previousTapEndTimestamp <= Self.maximumGapBetweenTapsInSeconds {
            self.previousTapEndTimestamp = nil
            return true
        }

        previousTapEndTimestamp = timestamp
        return false
    }

    /// Call for every non-modifier key press: ctrl+c while Control is down is a
    /// shortcut, not a tap; typing between the taps cancels the pending tap.
    mutating func handleNonModifierKeyDown() {
        if controlKeyDownTimestamp != nil {
            isCurrentControlPressDisqualified = true
        }
        previousTapEndTimestamp = nil
    }
}
