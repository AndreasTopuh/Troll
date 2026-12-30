//
//  TrollQuestionAnswerGate.swift
//  leanring-buddy
//
//  Decides whether Gemini's answer_permission really is the user's answer to
//  the question Troll just asked. Only what the user says AFTER Troll has
//  started speaking the question counts.
//
//  Why: on 2026-11-15 the user said "All right, thank you" to a reminder
//  report; Troll Care's "continue tomorrow?" question was spoken right after,
//  and Gemini passed that earlier "thank you" on as "yes" — Troll said good
//  night and closed the conversation without the user answering.
//
//  Pure value type, unit-tested (leanring-buddyTests/TrollWellbeingTests.swift).
//

import Foundation

nonisolated struct TrollQuestionAnswerGate {
    enum Decision: Equatable {
        case accept(wasApproved: Bool)
        /// Not yet: kept for a few seconds in case the user's words are
        /// still being transcribed (the transcript can lag the tool call).
        case holdBack
    }

    static let secondsToWaitForLateAnswerTranscript: TimeInterval = 4

    private(set) var isQuestionOpen = false
    private var isWaitingForTrollToSpeakQuestion = false
    private var hasUserSpokenSinceQuestion = false
    private var heldBackAnswer: (wasApproved: Bool, date: Date)?

    /// A yes/no question was handed to Gemini (it has not said it yet).
    mutating func questionAsked() {
        isQuestionOpen = true
        isWaitingForTrollToSpeakQuestion = true
        hasUserSpokenSinceQuestion = false
        heldBackAnswer = nil
    }

    /// Troll's voice is heard: the first time after questionAsked() is the
    /// question itself — from then on the user's words can answer it.
    mutating func trollSpoke() {
        isWaitingForTrollToSpeakQuestion = false
    }

    /// The user said something. Returns a held-back answer that is now
    /// confirmed (the user replied within a few seconds of it), else nil.
    mutating func userSpoke(at date: Date) -> Bool? {
        guard isQuestionOpen, !isWaitingForTrollToSpeakQuestion else { return nil }
        hasUserSpokenSinceQuestion = true
        guard let heldBackAnswer else { return nil }
        self.heldBackAnswer = nil
        guard date.timeIntervalSince(heldBackAnswer.date) <= Self.secondsToWaitForLateAnswerTranscript else { return nil }
        return heldBackAnswer.wasApproved
    }

    /// Gemini called answer_permission.
    mutating func answerReceived(wasApproved: Bool, at date: Date) -> Decision {
        guard isQuestionOpen, !hasUserSpokenSinceQuestion else { return .accept(wasApproved: wasApproved) }
        heldBackAnswer = (wasApproved, date)
        return .holdBack
    }

    /// Answered, tapped ✓/✕, timed out or the session closed.
    mutating func questionClosed() {
        isQuestionOpen = false
        isWaitingForTrollToSpeakQuestion = false
        hasUserSpokenSinceQuestion = false
        heldBackAnswer = nil
    }
}
