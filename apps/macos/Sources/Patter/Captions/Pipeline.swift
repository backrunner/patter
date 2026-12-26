import AVFoundation
import CaptureKit
import CoreAudio
import PatterCore
import PatterLanguageKit

struct Caption: Identifiable {
    struct ID: Hashable {
        let source, epoch, segment: UInt64
    }
    let id: ID
    let sourceID: UInt64
    let source: String
    let start: UInt64
    let end: UInt64
    let text: String
    let translation: String?
    var speakerTurns: [SpeakerTurn] = []
    var languages: [String] = []
    var words: [TimedWord]?
    var timelineOrigin: UInt64? = nil
    var translationPending = false
    // Only populated on the live view's copy. Never archive a draft as a translation.
    var retainedTranslation: String? = nil
}

enum PipelineEvent {
    case started(UInt64, UInt64, String)
    case stopped(UInt64, UInt64?)
    /// The capture broke by itself. Comes before `.stopped`, with the source's name.
    case interrupted(UInt64, String, Error)
    /// Automatic music filtering started or stopped suppressing captions for this track.
    case musicSuppressed(UInt64, Bool)
    case caption(Caption)
    case preview(Caption)
    case emptyFinal(Caption.ID)
    case issue(String)
    case sessionFailure(String)
    case powerMode(CaptionPowerMode)
}

enum CaptionPowerMode: String {
    case normal, lowPower, hot

    static func current() -> Self {
        let system = ProcessInfo.processInfo
        if system.thermalState == .critical || system.thermalState == .serious { return .hot }
        return system.isLowPowerModeEnabled ? .lowPower : .normal
    }

    func allowsDraft(last: UInt64?, now: UInt64) -> Bool {
        switch self {
        case .normal: return true
        case .hot: return false
        case .lowPower:
            guard let last else { return true }
            return now - last >= 3_000_000_000
        }
    }
}

/// A file can wait on the decoder without losing its original media time.
/// Only read another bounded chunk when the preceding finals have been claimed.
final class FileFeed {
    private let file: FileAudioTrack
    private var cursor: UInt64 = 0

    init(_ file: FileAudioTrack) { self.file = file }

    func advance(core: OpaquePointer, id: UInt64, epoch: UInt64, now: UInt64) throws -> Bool {
        var stats = PatterSourceStats()
        guard patter_core_stats(core, id, epoch, &stats) else { throw PatterError("File source expired") }
        guard stats.ready_segments == 0 else { return false }
        let pcm = try file.readDue(nowNS: now)
        if !pcm.isEmpty {
            guard pcm.withUnsafeBufferPointer({
                patter_core_push(core, id, epoch, cursor, file.startNS + cursor * 62_500, $0.baseAddress, $0.count)
            }) else { throw PatterError("File audio clock rejected") }
            cursor += UInt64(pcm.count)
        }
        if file.isFinished && !patter_core_flush(core, id, epoch) { throw PatterError("File source expired") }
        return file.isFinished
    }
}

protocol ProcessAudioInput: AnyObject {
    var failure: AudioCaptureError? { get }
    func read(maxFrames: Int, channel: Int) -> CapturedPCM?
    func discardChannel(_ channel: Int)
    func stop()
}
extension ProcessAudioCapture: ProcessAudioInput {}
extension AudioInputDeviceCapture: ProcessAudioInput {}

struct AudioInputLane {
    // Keep hardware/virtual input IDs disjoint from process taps (<= UInt32.max, rightChannelBase = 1<<48)
    // and file sequences, while remaining exactly representable in SQLite and JSON.
    static let inputBase: UInt64 = 1 << 49
    static let rightChannelBase: UInt64 = 1 << 50
    let id: UInt64
    let channel: Int?

    static func lanes(for deviceID: UInt32, stereo: Bool) -> [Self] {
        let base = inputBase | UInt64(deviceID)
        if stereo { return [Self(id: base, channel: 0), Self(id: rightChannelBase | base, channel: 1)] }
        return [Self(id: base, channel: nil)]
    }

    func name(_ source: String) -> String {
        guard let channel else { return source }
        return source + " · " + (channel == 0 ? l("Channel 1", "声道 1") : l("Channel 2", "声道 2"))
    }
}

struct ProcessAudioLane {
    // Keep both channel identifiers exactly representable in SQLite and JSON.
    static let rightChannelBase: UInt64 = 1 << 48
    let id: UInt64
    let channel: Int?

    static func lanes(for object: UInt32, stereo: Bool) -> [Self] {
        let id = UInt64(object)
        if stereo { return [Self(id: id, channel: 0), Self(id: rightChannelBase | id, channel: 1)] }
        return [Self(id: id, channel: nil)]
    }

    func name(_ source: String) -> String {
        guard let channel else { return source }
        return source + " · " + (channel == 0 ? l("Left", "左声道") : l("Right", "右声道"))
    }
}

private final class InputTrack {
    let name: String
    let timelineOrigin: UInt64
    private(set) var epoch: UInt64
    let capture: ProcessAudioInput?
    let file: FileFeed?
    let speakerChannel: Int?
    var eof: Date?
    let resampler = InputResampler()
    var reportedLoss: UInt64 = 0
    var lastDraftAt: UInt64?
    private(set) var speakerScope = UUID().uuidString
    private(set) var earliestHostTime: UInt64 = 0
    var route = InferenceRoute.local
    var runner: RoutedInferenceWorker?
    var musicFilter: AudioMusicFilter?
    var musicFilterID: UUID?

    init(name: String, epoch: UInt64, capture: ProcessAudioInput, channel: Int?, origin: UInt64) {
        self.name = name
        timelineOrigin = origin
        self.epoch = epoch
        self.capture = capture
        file = nil
        speakerChannel = channel
    }

    init(name: String, epoch: UInt64, file: FileAudioTrack) {
        self.name = name
        timelineOrigin = file.startNS
        self.epoch = epoch
        self.file = FileFeed(file)
        speakerChannel = file.channel
        capture = nil
    }

    func turns(for result: InferenceResult, start: UInt64, end: UInt64) -> [SpeakerTurn] {
        guard let channel = speakerChannel, let text = result.text, !text.isEmpty else { return result.speakerTurns ?? [] }
        return [SpeakerTurn(start: 0, end: Double(end - start) / 1e9, speakers: [channel + 1],
                            text: text, language: result.language, translation: result.translation)]
    }

    func changeRoute(_ route: InferenceRoute, epoch: UInt64) {
        self.route = route
        self.epoch = epoch
        speakerScope = UUID().uuidString
        earliestHostTime = AudioGetCurrentHostTime()
        resampler.reset()
        reportedLoss = 0
        lastDraftAt = nil
    }
}

/// Converts one input stream to the mono 16 kHz format used by speech recognition.
final class InputResampler {
    private var converter: AVAudioConverter?
    private var resampleInput: AVAudioPCMBuffer?
    private var resampleOutput: AVAudioPCMBuffer?
    private var outputStart: UInt64 = 0
    private var expectedInput: UInt64?

    func reset() {
        converter?.reset()
        expectedInput = nil
    }

    func resample(_ chunk: CapturedPCM) throws -> (UInt64, [Float]) {
        if let expectedInput, expectedInput != chunk.sampleStart {
            converter?.reset()
            let gap = chunk.sampleStart > expectedInput ? chunk.sampleStart - expectedInput : 0
            outputStart += max(1, UInt64(Double(gap) * 16000 / chunk.sampleRate))
        }
        expectedInput = chunk.sampleStart + UInt64(chunk.samples.count)
        let start = outputStart
        if chunk.sampleRate == 16_000 {
            outputStart += UInt64(chunk.samples.count)
            return (start, chunk.samples)
        }
        if converter == nil || converter?.inputFormat.sampleRate != chunk.sampleRate {
            guard let input = AVAudioFormat(standardFormatWithSampleRate: chunk.sampleRate, channels: 1),
                  let output = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
                  let resampler = AVAudioConverter(from: input, to: output) else {
                throw PatterError(l("Unsupported audio format.", "不支持的音频格式。"))
            }
            resampler.primeMethod = .none
            converter = resampler
            resampleInput = nil
            resampleOutput = nil
        }
        let resampler = converter!
        let inputFrames = AVAudioFrameCount(chunk.samples.count)
        let capacity = AVAudioFrameCount(ceil(Double(chunk.samples.count) * 16000 / chunk.sampleRate)) + 128
        if resampleInput == nil || resampleInput!.frameCapacity < inputFrames {
            resampleInput = AVAudioPCMBuffer(pcmFormat: resampler.inputFormat, frameCapacity: max(inputFrames, 4096))
        }
        if resampleOutput == nil || resampleOutput!.frameCapacity < capacity {
            resampleOutput = AVAudioPCMBuffer(pcmFormat: resampler.outputFormat, frameCapacity: max(capacity, 2048))
        }
        guard let input = resampleInput, let output = resampleOutput else {
            throw PatterError(l("Audio buffer unavailable.", "音频缓冲不可用。"))
        }
        input.frameLength = inputFrames
        output.frameLength = 0
        chunk.samples.withUnsafeBufferPointer {
            input.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count)
        }
        var provided = false
        var error: NSError?
        let status = resampler.convert(to: output, error: &error) { _, flag in
            if provided { flag.pointee = .noDataNow; return nil }
            provided = true
            flag.pointee = .haveData
            return input
        }
        if status == .error { throw error ?? PatterError(l("Resampling failed.", "音频重采样失败。")) as NSError }
        outputStart += UInt64(output.frameLength)
        return (start, Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength))))
    }
}

/// Owns tap lifecycle and the Rust session on one serial queue, outside the HAL callback.
final class LivePipeline {
    private let queue = DispatchQueue(label: "app.patter.capture-consumer", qos: .userInitiated)
    private let core = patter_core_new()!
    private let executable: URL
    private let startupTimeout: TimeInterval
    private let readPowerMode: () -> CaptionPowerMode
    private var powerMode = CaptionPowerMode.normal
    private var nextPowerCheck: UInt64 = 0
    private let prepareCapture: (AudioProcessSource, CaptureCancellation, Bool) throws -> ProcessAudioInput
    private let prepareInputCapture: (AudioInputDevice, CaptureCancellation, Bool) throws -> ProcessAudioInput
    private let makeMusicFilter: (@escaping (Bool) -> Void) -> AudioMusicFilter
    private var tracks: [UInt64: InputTrack] = [:]
    private struct PendingSource {
        let token: UUID
        let cancellation: CaptureCancellation
        var route: InferenceRoute
        var filterMusic = false
    }
    private var pending: [UInt64: PendingSource] = [:]
    private let preparation: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "app.patter.tap-preparation"
        queue.maxConcurrentOperationCount = 2
        return queue
    }()
    private struct ActiveRequest {
        let token: UUID
        let start: Date
        var lastPartialStage: String?
        var lastPartialTime: UInt64 = 0

        // Preserve the first ASR and MT tokens and every stage boundary. A burst of
        // tokens between display frames doesn't need a SwiftUI update per token.
        mutating func shouldPublish(_ stage: String?, at now: UInt64) -> Bool {
            guard stage == "asr_partial" || stage == "partial" else { return true }
            if lastPartialStage == stage, now - lastPartialTime < 16_000_000 { return false }
            lastPartialStage = stage
            lastPartialTime = now
            return true
        }
    }
    private var busy = [UInt64: ActiveRequest]()
    private var target: String?
    private var alternateTarget: String?
    private var modelRoot: URL?
    private var timer: DispatchSourceTimer?
    var onEvent: ((PipelineEvent) -> Void)?

    init(executable: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker"),
         startupTimeout: TimeInterval = 20,
         readPowerMode: @escaping () -> CaptionPowerMode = CaptionPowerMode.current,
         prepareInputCapture: @escaping (AudioInputDevice, CaptureCancellation, Bool) throws -> ProcessAudioInput = {
             try AudioInputDeviceCapture(device: $0, cancellation: $1, stereo: $2)
         },
         makeMusicFilter: @escaping (@escaping (Bool) -> Void) -> AudioMusicFilter = {
             SoundAnalysisMusicGate(onChange: $0)
         },
         prepareCapture: @escaping (AudioProcessSource, CaptureCancellation, Bool) throws -> ProcessAudioInput = {
             try ProcessAudioCapture(sources: [$0], cancellation: $1, stereo: $2)
         }) {
        self.executable = executable
        self.startupTimeout = startupTimeout
        self.readPowerMode = readPowerMode
        self.prepareInputCapture = prepareInputCapture
        self.makeMusicFilter = makeMusicFilter
        self.prepareCapture = prepareCapture
    }

    deinit { patter_core_free(core) }

    func start(_ sources: [AudioProcessSource], models: URL, translation: String?,
               alternateTranslation: String? = nil,
               routes: [UInt64:InferenceRoute] = [:], stereoSources: Set<UInt32> = [],
               musicFilteredSources: Set<UInt32> = []) {
        queue.async { [self] in
            if tracks.isEmpty && pending.isEmpty { modelRoot = models; target = translation; alternateTarget = alternateTranslation }
            for source in sources {
                let stereo = stereoSources.contains(source.id)
                let filterMusic = musicFilteredSources.contains(source.id)
                let lanes = ProcessAudioLane.lanes(for: source.id, stereo: stereo)
                let possible = ProcessAudioLane.lanes(for: source.id, stereo: true)
                guard possible.allSatisfy({ tracks[$0.id] == nil && pending[$0.id] == nil }) else { continue }
                let token = UUID()
                let cancellation = CaptureCancellation()
                for lane in lanes {
                    pending[lane.id] = PendingSource(token: token, cancellation: cancellation,
                                                     route: routes[UInt64(source.id)] ?? .local, filterMusic: filterMusic)
                }
                queue.asyncAfter(deadline: .now() + startupTimeout) { [weak self] in
                    guard let self else { return }
                    let waiting = lanes.filter { self.pending[$0.id]?.token == token }
                    guard !waiting.isEmpty else { return }
                    let error = PatterError(l("Core Audio did not finish starting. Check system audio recording access and retry.",
                                              "Core Audio 启动超时。请检查系统音频录制权限后重试。"))
                    for lane in waiting {
                        self.emit(.interrupted(lane.id, source.name, error))
                        self.remove(lane.id)
                    }
                    self.emit(.sessionFailure(source.name + " · " + error.localizedDescription))
                }
                preparation.addOperation { [self] in
                    guard !cancellation.isCancelled else { return }
                    let outcome = Result { try prepareCapture(source, cancellation, stereo) }
                    queue.async { [self] in
                        var requests = [(ProcessAudioLane, InferenceRoute, Bool)]()
                        for lane in lanes where pending[lane.id]?.token == token {
                            if let entry = pending.removeValue(forKey: lane.id) { requests.append((lane, entry.route, entry.filterMusic)) }
                        }
                        guard !requests.isEmpty else {
                            if case .success(let tap) = outcome { tap.stop() }
                            return
                        }
                        switch outcome {
                        case .success(let tap):
                            let origin = DispatchTime.now().uptimeNanoseconds
                            // A lane may have been stopped while its sibling was starting.
                            for lane in lanes where !requests.contains(where: { $0.0.id == lane.id }) {
                                tap.discardChannel(lane.channel ?? 0)
                            }
                            for (lane, route, shouldFilterMusic) in requests {
                                let epoch = patter_core_start(core, lane.id)
                                guard epoch != 0 else {
                                    tap.discardChannel(lane.channel ?? 0)
                                    emit(.stopped(lane.id, nil))
                                    emit(.issue(source.name + " · " + l("Source could not start.", "来源启动失败。")))
                                    continue
                                }
                                let track = InputTrack(name: lane.name(source.name), epoch: epoch, capture: tap,
                                                       channel: lane.channel, origin: origin)
                                track.route = route
                                if shouldFilterMusic { attachMusicFilter(to: track, id: lane.id, epoch: epoch) }
                                tracks[lane.id] = track
                                emit(.started(lane.id, epoch, track.name))
                            }
                            if requests.contains(where: { tracks[$0.0.id] != nil }) { beginPolling() } else { tap.stop() }
                        case .failure(let error):
                            for (lane, _, _) in requests {
                                emit(.interrupted(lane.id, source.name, error))
                                emit(.stopped(lane.id, nil))
                            }
                            revokeCaptures(after: error, source: source.name)
                        }
                    }
                }
            }
        }
    }

    func startInputs(_ devices: [AudioInputDevice], models: URL, translation: String?,
                     alternateTranslation: String? = nil,
                     routes: [UInt64: InferenceRoute] = [:], stereoDevices: Set<UInt32> = []) {
        queue.async { [self] in
            if tracks.isEmpty && pending.isEmpty { modelRoot = models; target = translation; alternateTarget = alternateTranslation }
            for device in devices {
                let stereo = stereoDevices.contains(device.id) && device.channelCount >= 2
                let lanes = AudioInputLane.lanes(for: device.id, stereo: stereo)
                let possible = AudioInputLane.lanes(for: device.id, stereo: true)
                guard possible.allSatisfy({ tracks[$0.id] == nil && pending[$0.id] == nil }) else { continue }
                let token = UUID()
                let cancellation = CaptureCancellation()
                let route = routes[AudioInputLane.inputBase | UInt64(device.id)] ?? .local
                for lane in lanes {
                    pending[lane.id] = PendingSource(token: token, cancellation: cancellation, route: route)
                }
                queue.asyncAfter(deadline: .now() + startupTimeout) { [weak self] in
                    guard let self else { return }
                    let waiting = lanes.filter { self.pending[$0.id]?.token == token }
                    guard !waiting.isEmpty else { return }
                    for lane in waiting { self.remove(lane.id) }
                    self.emit(.issue(device.name + " · " + l("Audio input did not finish starting. Check Microphone access in System Settings and retry.",
                                                             "音频输入启动超时。请在系统设置中检查麦克风权限后重试。")))
                }
                preparation.addOperation { [self] in
                    guard !cancellation.isCancelled else { return }
                    let outcome = Result { try prepareInputCapture(device, cancellation, stereo) }
                    queue.async { [self] in
                        var requests = [(AudioInputLane, InferenceRoute)]()
                        for lane in lanes where pending[lane.id]?.token == token {
                            if let entry = pending.removeValue(forKey: lane.id) { requests.append((lane, entry.route)) }
                        }
                        guard !requests.isEmpty else {
                            if case .success(let capture) = outcome { capture.stop() }
                            return
                        }
                        switch outcome {
                        case .success(let capture):
                            let origin = DispatchTime.now().uptimeNanoseconds
                            for lane in lanes where !requests.contains(where: { $0.0.id == lane.id }) {
                                capture.discardChannel(lane.channel ?? 0)
                            }
                            for (lane, laneRoute) in requests {
                                let epoch = patter_core_start(core, lane.id)
                                guard epoch != 0 else {
                                    capture.discardChannel(lane.channel ?? 0)
                                    emit(.stopped(lane.id, nil))
                                    emit(.issue(device.name + " · " + l("Audio input could not start.", "音频输入启动失败。")))
                                    continue
                                }
                                let track = InputTrack(name: lane.name(device.name), epoch: epoch, capture: capture,
                                                       channel: lane.channel, origin: origin)
                                track.route = laneRoute
                                tracks[lane.id] = track
                                emit(.started(lane.id, epoch, track.name))
                            }
                            if requests.contains(where: { tracks[$0.0.id] != nil }) { beginPolling() } else { capture.stop() }
                        case .failure(let error):
                            for (lane, _) in requests { emit(.stopped(lane.id, nil)) }
                            emit(.issue(device.name + " · " + error.localizedDescription))
                        }
                    }
                }
            }
        }
    }

    func startFile(_ url: URL, id: UInt64, models: URL, translation: String?, alternateTranslation: String? = nil,
                   route: InferenceRoute = .local, channel: Int? = nil, startNS: UInt64? = nil) {
        queue.async { [self] in
            do {
                if tracks.isEmpty && pending.isEmpty { modelRoot = models; target = translation; alternateTarget = alternateTranslation }
                let file = try FileAudioTrack(url: url, startNS: startNS ?? DispatchTime.now().uptimeNanoseconds, channel: channel)
                let epoch = patter_core_start(core, id)
                guard epoch != 0 else { throw PatterError("Could not start file source") }
                let base = url.deletingPathExtension().lastPathComponent
                let name = base + (channel.map { " · " + l("Channel", "声道") + " " + String($0 + 1) } ?? "")
                tracks[id] = InputTrack(name: name, epoch: epoch, file: file)
                tracks[id]?.route = route
                emit(.started(id, epoch, name))
                beginPolling()
            } catch {
                emit(.stopped(id, nil)); emit(.issue(error.localizedDescription))
            }
        }
    }

    private func beginPolling() {
        guard timer == nil else { return }
        let pulse = DispatchSource.makeTimerSource(queue: queue)
        pulse.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
        pulse.setEventHandler { [weak self] in self?.tick() }
        timer = pulse
        pulse.resume()
    }

    /// Discard work authorized for the old destination. Independent tracks keep
    /// their clocks, buffers and in-flight requests.
    func changeRoutes(_ updates: [UInt64: InferenceRoute]) {
        queue.async { [self] in
            for (id, route) in updates {
                if pending[id] != nil {
                    pending[id]?.route = route
                    continue
                }
                guard let track = tracks[id] else { continue }
                busy.removeValue(forKey: id)
                track.runner?.stop()
                track.runner = nil
                _ = patter_core_stop(core, id, track.epoch)
                let epoch = patter_core_start(core, id)
                guard epoch != 0 else {
                    remove(id)
                    emit(.issue(track.name + " · " + l("Could not switch device.", "无法切换推理设备。")))
                    continue
                }
                track.changeRoute(route, epoch: epoch)
                if track.musicFilter != nil {
                    attachMusicFilter(to: track, id: id, epoch: epoch)
                }
                emit(.started(id, epoch, track.name))
            }
        }
    }

    /// Enable or disable live music suppression on pending or active automatic tracks.
    func setMusicFilter(_ enabled: Bool, for ids: Set<UInt64>) {
        guard !ids.isEmpty else { return }
        queue.async { [self] in
            for id in ids {
                if pending[id] != nil {
                    pending[id]?.filterMusic = enabled
                    continue
                }
                guard let track = tracks[id] else { continue }
                if enabled {
                    if track.musicFilter == nil {
                        attachMusicFilter(to: track, id: id, epoch: track.epoch)
                    }
                } else if track.musicFilter != nil {
                    track.musicFilterID = nil
                    track.musicFilter?.finish()
                    track.musicFilter = nil
                    emit(.musicSuppressed(id, false))
                }
            }
        }
    }

    private func attachMusicFilter(to track: InputTrack, id: UInt64, epoch: UInt64) {
        track.musicFilter?.finish()
        let filterID = UUID()
        track.musicFilterID = filterID
        track.musicFilter = makeMusicFilter { [weak self] suppressed in
            self?.queue.async { [weak self] in
                guard let self, let current = self.tracks[id], current.epoch == epoch,
                      current.musicFilterID == filterID else { return }
                self.emit(.musicSuppressed(id, suppressed))
            }
        }
    }

    func stop(_ id: UInt64) { queue.async { self.remove(id) } }
    func stopAll() { queue.async { self.removeAll() } }
    func shutdown() { queue.sync { removeAll() } }
    private func removeAll() {
        for id in Set(tracks.keys).union(pending.keys) { remove(id) }
    }

    /// On return, affected rings discard input, queued models are cancelled
    /// and callbacks from retired epochs can no longer publish.
    func exclude(_ ids: Set<UInt64>) { queue.sync { ids.forEach(remove) } }

    /// Losing access applies to every source, not only to the one that noticed.
    private func revokeCaptures(after error: Error, source: String) {
        guard let failure = error as? AudioCaptureError, case .permission = failure else { return }
        let taps = tracks.compactMap { $0.value.capture == nil ? nil : $0.key }
        for id in Set(taps).union(pending.keys) { remove(id) }
        emit(.sessionFailure(source + " · " + error.localizedDescription))
    }

    private func remove(_ id: UInt64) {
        if let preparation = pending.removeValue(forKey: id) {
            if !pending.values.contains(where: { $0.token == preparation.token }) { preparation.cancellation.cancel() }
            emit(.stopped(id, nil))
        }
        guard let track = tracks.removeValue(forKey: id) else { return }
        _ = patter_core_stop(core, id, track.epoch)
        if let tap = track.capture {
            if tracks.values.contains(where: { $0.capture === tap }) { tap.discardChannel(track.speakerChannel ?? 0) }
            else { tap.stop() }
        }
        busy.removeValue(forKey: id)
        track.musicFilter?.finish()
        track.musicFilter = nil
        track.runner?.stop()
        track.runner = nil
        if tracks.isEmpty {
            timer?.cancel()
            timer = nil
            nextPowerCheck = 0
            if powerMode != .normal { powerMode = .normal; emit(.powerMode(.normal)) }
        }
        emit(.stopped(id, track.epoch))
    }

    private func emit(_ event: PipelineEvent) {
        guard let onEvent else { return }
        DispatchQueue.main.async { onEvent(event) }
    }

    private func tick() {
        for (id, track) in tracks {
            do {
                if let failure = track.capture?.failure { throw failure }
                for _ in 0..<24 {
                    guard let chunk = track.capture?.read(maxFrames: 4096, channel: track.speakerChannel ?? 0) else {
                        if let failure = track.capture?.failure { throw failure }
                        break
                    }
                    // HAL may still hold audio captured before the route changed.
                    guard chunk.hostTime >= track.earliestHostTime else { continue }
                    let (start, pcm) = try track.resampler.resample(chunk)
                    track.musicFilter?.feed(pcm)
                    let time = AudioConvertHostTimeToNanos(chunk.hostTime)
                    guard pcm.withUnsafeBufferPointer({
                        patter_core_push(core, id, track.epoch, start, time, $0.baseAddress, $0.count)
                    }) else { throw PatterError(l("Source clock changed. Restart this source.", "音频时钟已变化，请重新开始该来源。")) }
                }
                if let file = track.file, track.eof == nil,
                   try file.advance(core: core, id: id, epoch: track.epoch, now: DispatchTime.now().uptimeNanoseconds) {
                    track.eof = Date()
                }
                var stats = PatterSourceStats()
                if patter_core_stats(core, id, track.epoch, &stats) {
                    if let eof = track.eof, stats.ready_segments == 0, busy[id] == nil, Date().timeIntervalSince(eof) > 3 {
                        remove(id)
                        continue
                    }
                    let lost = stats.dropped_segments + stats.discontinuities
                    if lost > track.reportedLoss {
                        track.reportedLoss = lost
                        emit(.issue(track.name + " · " + l("Audio gap", "音频有缺口")))
                    }
                }
            } catch {
                emit(.interrupted(id, track.name, error))
                remove(id)
                revokeCaptures(after: error, source: track.name)
            }
        }
        for (id, job) in busy where Date().timeIntervalSince(job.start) > 120 {
            let name = tracks[id]?.name ?? ""
            emit(.issue(name + " · " + l("Inference timed out. Restart this source to retry.", "推理超时，请重新开始此来源。")))
            remove(id)
        }
        // The GPU scheduler has one local child. Independent network stages and multi-source
        // queues can progress concurrently without waiting for the next timer tick.
        let maxInFlight = max(4, min(8, tracks.count))
        guard !tracks.isEmpty, busy.count < maxInFlight else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if now >= nextPowerCheck {
            nextPowerCheck = now + 1_000_000_000
            let updated = tracks.values.contains { $0.route.asr == nil } ? readPowerMode() : .normal
            if updated != powerMode { powerMode = updated; emit(.powerMode(updated)) }
        }
        var suppressedDrafts = Set<UInt64>()
        while busy.count < maxInFlight {
            let excluded = Array(busy.keys)
            func next(_ draft: Bool) -> UnsafeMutablePointer<PatterSegment>? {
                var skipped = excluded
                if draft {
                    skipped += suppressedDrafts
                    if powerMode != .normal {
                        skipped += tracks.compactMap { id, track in
                            track.route.asr == nil && !powerMode.allowsDraft(last: track.lastDraftAt, now: now) ? id : nil
                        }
                    }
                }
                return skipped.withUnsafeBufferPointer {
                    patter_core_next_available(core, $0.baseAddress, $0.count, draft)
                }
            }
            let final = next(false)
            let isDraft = final == nil
            guard let ptr = final ?? next(true) else { break }
            defer { patter_segment_free(ptr) }
            let segment = ptr.pointee
            let id = segment.source_id, epoch = segment.epoch, start = segment.start_ns, end = segment.end_ns
            let key = Caption.ID(source: id, epoch: epoch, segment: segment.segment_id)
            guard let track = tracks[id], let root = modelRoot else { break }
            if let filter = track.musicFilter, filter.shouldSuppress(isDraft: isDraft) {
                if isDraft {
                    suppressedDrafts.insert(id)
                } else {
                    emit(.emptyFinal(key))
                }
                continue
            }
            track.lastDraftAt = isDraft ? now : nil
            let name = track.name
            let token = UUID()
            if track.runner == nil {
                track.runner = RoutedInferenceWorker(asr: ModelLibrary.selectedURL(for:"asr", in:root),
                    mt: ModelLibrary.selectedURL(for:"mt", in:root), route:.local,
                    diarizer: ModelLibrary.selectedDiarizer(in:root), executable: executable)
            }
            busy[id] = ActiveRequest(token: token, start: Date())
            let samples = Array(UnsafeBufferPointer(start: segment.samples, count: segment.count))
            let translating = target != nil
            let publishIncremental: (InferenceResult) -> Void = { [weak self] reply in
                guard let self, let text = reply.text, !text.isEmpty else { return }
                self.queue.async {
                    guard self.busy[id]?.token == token, patter_core_is_current(self.core, id, epoch) else { return }
                    if self.tracks[id]?.musicFilter?.isSuppressed == true { return }
                    // Under `.hot` thermal throttling, suppress speculative partial churn and deliver final captions cleanly.
                    if self.powerMode == .hot && (isDraft || reply.stage == "asr_partial" || reply.stage == "partial") {
                        return
                    }
                    guard self.busy[id]?.shouldPublish(reply.stage, at: DispatchTime.now().uptimeNanoseconds) == true else { return }
                    let line = Caption(id: key, sourceID: id, source: name, start: start, end: end, text: text, translation: reply.translation,
                                       speakerTurns: track.turns(for: reply, start: start, end: end), languages: reply.languages ?? [], words: reply.words,
                                       timelineOrigin: track.timelineOrigin, translationPending: translating)
                    // Stream partial ASR updates and live drafts as `.preview` (never archiving half-decoded text),
                    // while committing final originals and progressive translations in place via `.caption`.
                    if isDraft || reply.stage == "asr_partial" {
                        self.emit(.preview(line))
                    } else {
                        self.emit(.caption(line))
                    }
                }
            }
            let effectiveTarget = isDraft ? (track.route.mt == nil && powerMode == .normal ? target : nil) : target
            let effectiveAlternateTarget = effectiveTarget != nil ? alternateTarget : nil
            track.runner!.run(samples: samples, target: effectiveTarget, alternateTarget: effectiveAlternateTarget,
                        sourceID: isDraft || track.speakerChannel != nil ? nil : track.speakerScope,
                        cacheScope:"\(track.speakerScope):\(key.segment)", isDraft:isDraft,
                        route: track.route, original: publishIncremental) { [weak self] result in
                guard let self else { return }
                self.queue.async {
                    guard self.busy[id]?.token == token else { return }
                    self.busy.removeValue(forKey: id)
                    guard patter_core_is_current(self.core, id, epoch) else { return }
                    if self.tracks[id]?.musicFilter?.isSuppressed == true {
                        if !isDraft { self.emit(.emptyFinal(key)) }
                        return
                    }
                    switch result {
                    case .success(let reply):
                        if let text = reply.text, !text.isEmpty {
                            let line = Caption(id: key, sourceID: id, source: name, start: start, end: end, text: text, translation: reply.translation,
                                               speakerTurns: track.turns(for: reply, start: start, end: end), languages: reply.languages ?? [], words: reply.words,
                                               timelineOrigin: track.timelineOrigin, translationPending: isDraft && translating)
                            self.emit(isDraft ? .preview(line) : .caption(line))
                        } else if !isDraft { self.emit(.emptyFinal(key)) }
                        if !isDraft, self.tracks[id]?.eof != nil { self.tracks[id]?.eof = Date() }
                        if let why = reply.translationError { self.emit(.issue(name + " · " + why)) }
                    case .failure(let error):
                        self.emit(.issue(name + " · " + error.localizedDescription))
                        self.remove(id)
                    }
                }
            }
            // Only dispatch at most one draft per tick to avoid crowding out incoming finals.
            if isDraft { break }
        }
    }
}
