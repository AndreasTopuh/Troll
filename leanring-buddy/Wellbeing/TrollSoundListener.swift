//
//  TrollSoundListener.swift
//  leanring-buddy
//
//  Troll Care's ears: the microphone audio Troll already takes in (the
//  "Hi Troll" listener and the realtime voice session) is also given to
//  Apple's built-in sound classifier (SoundAnalysis, version 1: a network
//  over log-mel spectrograms, 303 sound types, on this Mac). Only the TYPE
//  of sound comes out — talking, singing, laughing, coughing, chewing… —
//  never words, and nothing is recorded or sent.
//
//  Off unless the user switches "Listen to sounds" on in Troll Care.
//  Called from audio threads, so it is not tied to the main actor.
//

import AVFoundation
import Foundation
import SoundAnalysis

nonisolated final class TrollSoundListener: NSObject, SNResultsObserving, @unchecked Sendable {
    static let shared = TrollSoundListener()

    /// One classification window and the overlap between windows: a result
    /// every ~0.75 s, each about 1.5 s of sound.
    static let windowSeconds: Double = 1.5
    static let overlapFactor: Double = 0.5
    static var secondsPerResult: Double { windowSeconds * (1 - overlapFactor) }

    private let stateLock = NSLock()
    private let analysisQueue = DispatchQueue(label: "troll.sound-analysis", qos: .utility)
    private var isEnabledValue = false
    private var streamAnalyzer: SNAudioStreamAnalyzer?
    private var analyzerFormat: AVAudioFormat?
    private var nextFramePosition: AVAudioFramePosition = 0
    private var classificationFailureCount = 0
    private var onSoundKindHandler: (@Sendable (TrollSoundKind?, Date) -> Void)?

    /// Delivered on the main thread: the kind heard in one window (nil = nothing clear).
    func setSoundKindHandler(_ soundKindHandler: @escaping @Sendable (TrollSoundKind?, Date) -> Void) {
        stateLock.lock()
        onSoundKindHandler = soundKindHandler
        stateLock.unlock()
    }

    var isEnabled: Bool {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return isEnabledValue
        }
        set {
            stateLock.lock()
            isEnabledValue = newValue
            if !newValue {
                // Drop the analyzer so nothing is kept while switched off.
                streamAnalyzer = nil
                analyzerFormat = nil
            }
            stateLock.unlock()
        }
    }

    /// From a microphone tap (any thread). Cheap when switched off.
    func analyze(_ microphoneBuffer: AVAudioPCMBuffer) {
        stateLock.lock()
        guard isEnabledValue else {
            stateLock.unlock()
            return
        }
        // A new microphone format (another tap, another device): a new analyzer.
        if analyzerFormat.map({ !$0.isEqual(microphoneBuffer.format) }) ?? true {
            streamAnalyzer = makeStreamAnalyzer(for: microphoneBuffer.format)
            analyzerFormat = microphoneBuffer.format
            nextFramePosition = 0
        }
        guard let streamAnalyzer else {
            stateLock.unlock()
            return
        }
        let framePosition = nextFramePosition
        nextFramePosition += AVAudioFramePosition(microphoneBuffer.frameLength)
        stateLock.unlock()
        // Apple's own sample hands the tap buffer to a serial queue like this.
        analysisQueue.async {
            streamAnalyzer.analyze(microphoneBuffer, atAudioFramePosition: framePosition)
        }
    }

    private func makeStreamAnalyzer(for microphoneFormat: AVAudioFormat) -> SNAudioStreamAnalyzer? {
        do {
            let newStreamAnalyzer = SNAudioStreamAnalyzer(format: microphoneFormat)
            let classifySoundRequest = try SNClassifySoundRequest(classifierIdentifier: .version1)
            classifySoundRequest.windowDuration = CMTime(seconds: Self.windowSeconds, preferredTimescale: 48_000)
            classifySoundRequest.overlapFactor = Self.overlapFactor
            try newStreamAnalyzer.add(classifySoundRequest, withObserver: self)
            print("👂 Sound types: listening (\(Int(microphoneFormat.sampleRate)) Hz, nothing recorded)")
            return newStreamAnalyzer
        } catch {
            print("⚠️ Sound types: the classifier could not start (\(error.localizedDescription))")
            return nil
        }
    }

    // MARK: SNResultsObserving (on the analysis queue)

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let classificationResult = result as? SNClassificationResult else { return }
        let classifications = classificationResult.classifications.prefix(8).map { (label: $0.identifier, confidence: $0.confidence) }
        let heardKind = TrollSoundKind.bestKind(fromClassifications: Array(classifications))?.kind
        stateLock.lock()
        let soundKindHandler = onSoundKindHandler
        stateLock.unlock()
        let heardDate = Date()
        DispatchQueue.main.async {
            soundKindHandler?(heardKind, heardDate)
        }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        classificationFailureCount += 1
        if classificationFailureCount <= 3 {
            print("⚠️ Sound types: classification failed (\(error.localizedDescription))")
        }
    }
}
