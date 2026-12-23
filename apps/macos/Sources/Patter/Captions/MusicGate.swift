import AVFoundation
import Foundation
import SoundAnalysis

/// Per-window speech vs. music confidence scores extracted from SoundAnalysis.
struct MusicWindowScore: Sendable, Equatable {
    let speech: Double
    let music: Double
    let singing: Double

    /// Instrumental music or vocal singing without clear spoken speech.
    /// Deliberately conservative so narration over background music stays captioned.
    var isMusicDominant: Bool {
        (music >= 0.45 && speech < 0.25)
            || (singing >= 0.35 && speech < 0.35)
            || (singing >= 0.45 && singing > speech)
    }

    var isSpeechDominant: Bool {
        speech >= 0.35 && !(singing >= 0.45 && singing > speech)
    }
}

/// Pure hysteresis state machine for suppressing music in automatic captions.
/// - Before speech is heard: suppresses on the first music window so songs do not flash lyrics.
/// - After speech is heard: requires consecutive music windows so brief jingles do not cut off talk.
/// - While suppressed: a single speech window resumes captions immediately.
struct MusicGateDecision: Sendable, Equatable {
    enum Phase: Equatable, Sendable {
        case warmup
        case uncertain
        case speech
        case music
    }

    private(set) var phase = Phase.warmup
    private var sawSpeech = false
    private var consecutiveMusic = 0
    private var quietAfterMusic = 0

    var isSuppressed: Bool { phase == .music }

    func shouldSuppress(isDraft: Bool) -> Bool {
        switch phase {
        case .music: return true
        case .warmup: return isDraft
        case .uncertain, .speech: return false
        }
    }

    /// Updates state from one analysis window. Returns `true` when `isSuppressed` changed.
    @discardableResult
    mutating func observe(_ score: MusicWindowScore) -> Bool {
        let wasSuppressed = isSuppressed
        if score.isSpeechDominant {
            sawSpeech = true
            consecutiveMusic = 0
            quietAfterMusic = 0
            phase = .speech
        } else if score.isMusicDominant {
            consecutiveMusic += 1
            quietAfterMusic = 0
            let required = sawSpeech ? 2 : 1
            if consecutiveMusic >= required { phase = .music }
        } else {
            consecutiveMusic = 0
            if phase == .warmup {
                phase = .uncertain
            } else if phase == .music {
                quietAfterMusic += 1
                if quietAfterMusic >= 4 {
                    phase = .uncertain
                    quietAfterMusic = 0
                }
            }
        }
        return isSuppressed != wasSuppressed
    }
}

/// Per-track filter attached to automatic captures to skip music and singing before ASR.
protocol AudioMusicFilter: AnyObject {
    var isSuppressed: Bool { get }
    func feed(_ samples: [Float])
    func shouldSuppress(isDraft: Bool) -> Bool
    func finish()
}

/// Uses macOS's built-in SoundAnalysis classifier (no extra model download) to suppress
/// music and singing on automatic caption tracks while preserving speech over BGM.
final class SoundAnalysisMusicGate: AudioMusicFilter, @unchecked Sendable {
    private static let sampleRate: Double = 16_000
    private static let batchSize = 4096 // ~256 ms per SoundAnalysis dispatch instead of 100/sec
    private static let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
    private static let speechLabels = ["speech", "whispering"]
    private static let singingLabels = ["singing", "choir_singing", "rapping", "humming"]

    /// Separate observer avoids a strong retain cycle between `SNAudioStreamAnalyzer` and the gate.
    private final class Observer: NSObject, SNResultsObserving {
        weak var gate: SoundAnalysisMusicGate?
        init(_ gate: SoundAnalysisMusicGate) { self.gate = gate }
        func request(_ request: SNRequest, didProduce result: SNResult) { gate?.handleResult(result) }
        func request(_ request: SNRequest, didFailWithError error: Error) { gate?.handleFailure() }
    }

    private let analysisQueue = DispatchQueue(label: "app.patter.music-gate", qos: .utility)
    private let lock = NSLock()
    private var decision = MusicGateDecision()
    private var pendingSamples: [Float] = []
    private var fedSamples = 0
    private var finished = false
    private var unavailable = false
    // Owned exclusively by `analysisQueue`.
    private var position: AVAudioFramePosition = 0
    private var analyzer: SNAudioStreamAnalyzer?
    private var observer: Observer?
    private var reusableBuffer: AVAudioPCMBuffer?
    private let onChange: (Bool) -> Void

    init(onChange: @escaping (Bool) -> Void = { _ in }) {
        self.onChange = onChange
        pendingSamples.reserveCapacity(Self.batchSize * 2)
        analysisQueue.async { [weak self] in
            self?.ensureAnalyzer()
        }
    }

    deinit {
        let current = analyzer
        analyzer = nil
        current?.removeAllRequests()
    }

    var isSuppressed: Bool {
        lock.withLock { decision.isSuppressed }
    }

    func feed(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        let chunk: [Float]? = lock.withLock {
            guard !finished && !unavailable else { return nil }
            fedSamples += samples.count
            pendingSamples.reserveCapacity(pendingSamples.count + samples.count)
            for s in samples {
                pendingSamples.append(s.isFinite ? min(max(s, -1), 1) : 0)
            }
            guard pendingSamples.count >= Self.batchSize else { return nil }
            let ready = pendingSamples
            pendingSamples.removeAll(keepingCapacity: true)
            return ready
        }
        if let chunk {
            analysisQueue.async { [weak self] in
                self?.analyze(chunk)
            }
        }
    }

    func shouldSuppress(isDraft: Bool) -> Bool {
        let flush: (chunk: [Float]?, needsSync: Bool) = lock.withLock {
            guard !finished && !unavailable && !isDraft && decision.phase == .warmup && fedSamples >= Int(Self.sampleRate) else {
                return (nil, false)
            }
            let tail = pendingSamples.isEmpty ? nil : pendingSamples
            pendingSamples.removeAll(keepingCapacity: true)
            return (tail, true)
        }
        if flush.needsSync {
            analysisQueue.sync {
                if let tail = flush.chunk { self.analyze(tail) }
            }
        }
        return lock.withLock { unavailable ? false : decision.shouldSuppress(isDraft: isDraft) }
    }

    func finish() {
        let shouldFinish = lock.withLock { () -> Bool in
            guard !finished else { return false }
            finished = true
            pendingSamples.removeAll()
            return true
        }
        guard shouldFinish else { return }
        analysisQueue.async { [weak self] in
            guard let self else { return }
            self.analyzer?.completeAnalysis()
            self.analyzer?.removeAllRequests()
            self.analyzer = nil
            self.observer = nil
            self.reusableBuffer = nil
        }
    }

    private func ensureAnalyzer() {
        guard analyzer == nil, !lock.withLock({ finished || unavailable }) else { return }
        do {
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            request.windowDuration = CMTime(seconds: 1.0, preferredTimescale: CMTimeScale(Self.sampleRate))
            request.overlapFactor = 0.5
            let stream = SNAudioStreamAnalyzer(format: Self.format)
            // SNAudioStreamAnalyzer holds its observer weakly, so retain it here.
            let listener = Observer(self)
            try stream.add(request, withObserver: listener)
            observer = listener
            analyzer = stream
        } catch {
            lock.withLock { unavailable = true }
        }
    }

    private func analyze(_ samples: [Float]) {
        guard !samples.isEmpty, !lock.withLock({ finished || unavailable }) else { return }
        if analyzer == nil { ensureAnalyzer() }
        guard let analyzer else { return }
        let frameCount = AVAudioFrameCount(samples.count)
        if reusableBuffer == nil || reusableBuffer!.frameCapacity < frameCount {
            reusableBuffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: max(frameCount, AVAudioFrameCount(Self.batchSize)))
        }
        guard let buffer = reusableBuffer else { return }
        buffer.frameLength = frameCount
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress, let channel = buffer.floatChannelData?[0] else { return }
            channel.update(from: base, count: samples.count)
        }
        analyzer.analyze(buffer, atAudioFramePosition: position)
        position += AVAudioFramePosition(samples.count)
    }

    private func handleResult(_ result: SNResult) {
        guard let classification = result as? SNClassificationResult else { return }
        let speech = Self.speechLabels.compactMap { classification.classification(forIdentifier: $0)?.confidence }.max() ?? 0
        let singing = Self.singingLabels.compactMap { classification.classification(forIdentifier: $0)?.confidence }.max() ?? 0
        let rawMusic = classification.classification(forIdentifier: "music")?.confidence ?? 0
        let score = MusicWindowScore(speech: speech, music: max(rawMusic, singing), singing: singing)
        let update: Bool? = lock.withLock {
            guard !finished else { return nil }
            return decision.observe(score) ? decision.isSuppressed : nil
        }
        if let suppressed = update { onChange(suppressed) }
    }

    private func handleFailure() {
        let wasSuppressed = lock.withLock { () -> Bool in
            let prev = decision.isSuppressed
            unavailable = true
            decision = MusicGateDecision()
            return prev
        }
        if wasSuppressed { onChange(false) }
    }
}
