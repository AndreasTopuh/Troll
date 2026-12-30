//
//  TrollSiriInbox.swift
//  leanring-buddy
//
//  Requests that reach Troll from Siri or the Shortcuts app ("Hey Siri, ask
//  Troll" → "send Labu a WhatsApp message …"), instead of from Troll's own
//  microphone. When Troll is not running, macOS launches it just to run the
//  Siri request, and the request can arrive before CompanionManager has
//  started — so requests wait here until Troll connects, then run in order.
//  Pure, unit-tested: leanring-buddyTests/TrollSiriInboxTests.swift
//  (scripts/dev/run_siri_tests.sh).
//

import Foundation

final class TrollSiriInbox {
    /// The one inbox the Siri intent and the app delegate share.
    static let shared = TrollSiriInbox()

    enum ReceiveResult: Equatable {
        /// Troll is running: the request was handed to it right away.
        case handedToTroll
        /// Troll is still starting (Siri launched it): it runs once Troll connects.
        case waitingForTrollToStart
        /// Nothing but spaces — there is nothing to do.
        case ignoredBecauseEmpty
    }

    private var handRequestToTroll: ((String) -> Void)?
    private var requestsWaitingForTrollToStart: [String] = []

    /// Called once by the app delegate after CompanionManager started. Requests
    /// that arrived while Troll was starting are handed over first, in order.
    func connect(handRequestToTroll: @escaping (String) -> Void) {
        self.handRequestToTroll = handRequestToTroll
        let requestsThatWaited = requestsWaitingForTrollToStart
        requestsWaitingForTrollToStart.removeAll()
        for waitingRequest in requestsThatWaited {
            handRequestToTroll(waitingRequest)
        }
    }

    /// Called by the Siri intent with what the user said.
    func receive(_ spokenRequest: String) -> ReceiveResult {
        let trimmedRequest = spokenRequest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRequest.isEmpty else { return .ignoredBecauseEmpty }
        guard let handRequestToTroll else {
            requestsWaitingForTrollToStart.append(trimmedRequest)
            return .waitingForTrollToStart
        }
        handRequestToTroll(trimmedRequest)
        return .handedToTroll
    }
}
