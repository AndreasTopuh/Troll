//
//  WakeWordListener.swift
//  leanring-buddy
//
//  Always-on listener for "Hi Troll". Uses Apple's ON-DEVICE speech
//  recognition, so audio never leaves the Mac. When the phrase is heard it
//  stops itself (freeing the microphone for the real dictation) and calls
//  `onWakePhraseDetected`. CompanionManager decides when to start/stop it,
//  for example it is paused while Flow is listening to a command or speaking.
//

import AVFoundation
import Foundation
import Speech

@MainActor
final class WakeWordListener {
    enum ListenMode: Equatable {
        case wakeWordOnly
        case bargeInInterrupt
    }

    var onWakePhraseDetected: (() -> Void)?
    var onBargeInInterruptDetected: ((WakePhraseMatcher.BargeInDecision) -> Void)?
    var spokenTextProvider: (() -> String)?
    var isHeadphonesProvider: (() -> Bool)?

    private(set) var isListening = false
    private(set) var currentMode: ListenMode = .wakeWordOnly

    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var hasHeardTranscriptInSession = false
    /// Apple ends a recognition task after about a minute, so restart a fresh
    /// one before that; a new task also forgets old text that could re-trigger.
    private var recognitionRestartWorkItem: DispatchWorkItem?
    private static let recognitionTaskLifetimeInSeconds: TimeInterval = 50
    /// Every recognition session gets a number: Apple also calls the handler
    /// of a task cancelled on restart, after the next session started — only
    /// the current session's end may restart (WakeWordRestartPolicy).
    private var currentRecognitionSessionNumber = 0
    private var currentRecognitionSessionStartDate = Date.distantPast

    /// "Hi Troll" is English, so the wake word always uses the English recognizer.
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))

    func startListening(mode: ListenMode = .wakeWordOnly) {
        if isListening {
            let previousMode = currentMode
            currentMode = mode
            // Switching between wake-word and barge-in after hearing audio: restart cleanly so stale transcripts never bleed across modes.
            if previousMode != mode && hasHeardTranscriptInSession {
                restartRecognitionSession()
            }
            return
        }
        currentMode = mode
        guard SFSpeechRecognizer.authorizationStatus() == .authorized,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let speechRecognizer,
              speechRecognizer.isAvailable else {
            return
        }
        guard speechRecognizer.supportsOnDeviceRecognition else {
            // Without on-device support, audio would be sent to Apple's servers
            // continuously — not acceptable for an always-on microphone.
            print("⚠️ Wake word: on-device speech recognition unavailable — 'Hi Troll' disabled")
            return
        }

        do {
            try startRecognitionSession(using: speechRecognizer)
            isListening = true
            print(mode == .bargeInInterrupt ? "👂 Interrupt listener: active" : "👂 Wake word: listening for \"Hi Troll\" / \"Wake up Troll\"")
        } catch {
            print("⚠️ Wake word: couldn't start microphone (\(error.localizedDescription))")
            tearDownRecognitionSession()
        }
    }

    func stopListening() {
        guard isListening else { return }
        isListening = false
        hasHeardTranscriptInSession = false
        tearDownRecognitionSession()
        print("👂 Wake word: paused")
    }

    private func startRecognitionSession(using speechRecognizer: SFSpeechRecognizer) throws {
        hasHeardTranscriptInSession = false
        let newRecognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        newRecognitionRequest.shouldReportPartialResults = true
        newRecognitionRequest.requiresOnDeviceRecognition = true
        newRecognitionRequest.taskHint = .search
        newRecognitionRequest.contextualStrings = [
            "Hi Troll", "Hey Troll", "Wake up Troll", "Wake up", "Troll", "Stop", "Wait", "Cancel",
            "Berhenti", "Tunggu", "Diam", "Cukup"
        ]

        let newAudioEngine = AVAudioEngine()
        let microphoneInputNode = newAudioEngine.inputNode
        let microphoneFormat = microphoneInputNode.outputFormat(forBus: 0)
        microphoneInputNode.installTap(onBus: 0, bufferSize: 1024, format: microphoneFormat) { audioBuffer, _ in
            newRecognitionRequest.append(audioBuffer)
            // Troll Care's sound types (does nothing unless switched on; nothing is recorded).
            TrollSoundListener.shared.analyze(audioBuffer)
        }
        newAudioEngine.prepare()
        try newAudioEngine.start()

        currentRecognitionSessionNumber += 1
        currentRecognitionSessionStartDate = Date()
        let recognitionSessionNumber = currentRecognitionSessionNumber
        recognitionTask = speechRecognizer.recognitionTask(with: newRecognitionRequest) { [weak self] recognitionResult, recognitionError in
            let heardTranscript = recognitionResult?.bestTranscription.formattedString ?? ""
            let didRecognitionEnd = recognitionError != nil || (recognitionResult?.isFinal ?? false)
            Task { @MainActor in
                self?.handleRecognitionUpdate(
                    heardTranscript: heardTranscript,
                    didRecognitionEnd: didRecognitionEnd,
                    recognitionSessionNumber: recognitionSessionNumber
                )
            }
        }

        audioEngine = newAudioEngine
        recognitionRequest = newRecognitionRequest
        scheduleRecognitionRestart()
    }

    private func handleRecognitionUpdate(heardTranscript: String, didRecognitionEnd: Bool, recognitionSessionNumber: Int) {
        guard isListening else { return }

        if !heardTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            hasHeardTranscriptInSession = true
        }

        switch currentMode {
        case .wakeWordOnly:
            if WakePhraseMatcher.containsWakePhrase(heardTranscript) {
                print("👂 Wake word detected in: \"\(heardTranscript)\"")
                stopListening()
                onWakePhraseDetected?()
                return
            }
        case .bargeInInterrupt:
            let spokenText = spokenTextProvider?() ?? ""
            let onHeadphones = isHeadphonesProvider?() ?? false
            let decision = WakePhraseMatcher.classifyBargeIn(
                heardTranscript: heardTranscript,
                ignoringSpokenText: spokenText,
                isOnHeadphones: onHeadphones
            )
            if decision != .none {
                print("🛑 Voice interrupt (\(decision)) detected in: \"\(heardTranscript)\"")
                stopListening()
                onBargeInInterruptDetected?(decision)
                return
            }
        }

        // A wake phrase from a just-replaced session still counts (above), but
        // only the current session's end may restart — otherwise the late
        // "ended" call of every cancelled task restarted the next one, ~11
        // times a second (system log 2026-11-16 15:10, 109 engines in 10 s).
        guard didRecognitionEnd,
              WakeWordRestartPolicy.mayRestart(afterEndOfSession: recognitionSessionNumber, currentSessionNumber: currentRecognitionSessionNumber) else {
            return
        }
        let secondsToWait = WakeWordRestartPolicy.secondsToWaitBeforeRestart(sessionStartDate: currentRecognitionSessionStartDate, now: Date())
        if secondsToWait > 0 {
            scheduleRecognitionRestart(afterSeconds: secondsToWait)
        } else {
            restartRecognitionSession()
        }
    }

    private func scheduleRecognitionRestart(afterSeconds secondsUntilRestart: TimeInterval = WakeWordListener.recognitionTaskLifetimeInSeconds) {
        recognitionRestartWorkItem?.cancel()
        let restartWorkItem = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.restartRecognitionSession()
            }
        }
        recognitionRestartWorkItem = restartWorkItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + secondsUntilRestart,
            execute: restartWorkItem
        )
    }

    private func restartRecognitionSession() {
        guard isListening, let speechRecognizer else { return }
        tearDownRecognitionSession()
        do {
            try startRecognitionSession(using: speechRecognizer)
        } catch {
            print("⚠️ Wake word: restart failed (\(error.localizedDescription))")
            isListening = false
        }
    }

    private func tearDownRecognitionSession() {
        recognitionRestartWorkItem?.cancel()
        recognitionRestartWorkItem = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        if let audioEngine {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        audioEngine = nil
    }
}
