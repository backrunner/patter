import CAudioBuffer
import CoreAudio
import Foundation

public struct CapturedPCM: Sendable {
    public let samples: [Float]
    public let sampleRate: Double
    /// Monotonic host clock ticks at the first frame in this batch.
    public let hostTime: UInt64
    public let sampleStart: UInt64
    /// Frames lost to backpressure immediately before this batch.
    public let droppedFrames: UInt64
}

/// A pending tap can be revoked even while Core Audio is still inside a
/// synchronous setup call. Revocation immediately closes its ring to the IOProc.
public final class CaptureCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var rings = Set<OpaquePointer>()

    public init() {}
    public func cancel() {
        lock.withLock {
            cancelled = true
            rings.forEach(PatterRingDiscard)
        }
    }
    public var isCancelled: Bool { lock.withLock { cancelled } }
    func check() throws { if isCancelled { throw CancellationError() } }
    func attach(_ ring: OpaquePointer) throws {
        try lock.withLock {
            guard !cancelled else { PatterRingDiscard(ring); throw CancellationError() }
            rings.insert(ring)
        }
    }
    func detach(_ ring: OpaquePointer) { _ = lock.withLock { rings.remove(ring) } }
}

/// Only continuous playback without a delivered frame indicates a stalled
/// capture. Quiet or paused applications may remain armed indefinitely.
struct CaptureWatchdog {
    private var playingSince: UInt64?
    mutating func stalled(at now: UInt64, outputRunning: Bool, receivedFrames: Bool) -> Bool {
        guard outputRunning && !receivedFrames else { playingSince = nil; return false }
        guard let since = playingSince else { playingSince = now; return false }
        return now >= since && now - since >= 8_000_000_000
    }
}

// Once detached from a capture this object belongs exclusively to its cleanup queue.
private final class HALResources {
    var tap: AudioObjectID = 0
    var aggregate: AudioObjectID = 0
    var ioProc: AudioDeviceIOProcID?
    var ring: OpaquePointer?
    var started = false
    var listeners: [PropertyListener] = []

    func release(on queue: DispatchQueue, retries: Int = 0) {
        listeners.removeAll()
        if started {
            let status = AudioDeviceStop(aggregate, ioProc)
            if status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
                started = false
            }
        }
        if let ioProc {
            let status = AudioDeviceDestroyIOProcID(aggregate, ioProc)
            if status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
                self.ioProc = nil
            }
        }
        if aggregate != 0 {
            let status = AudioHardwareDestroyAggregateDevice(aggregate)
            if status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
                aggregate = 0
                ioProc = nil
            }
        }
        if tap != 0 {
            let status = AudioHardwareDestroyProcessTap(tap)
            if status == noErr || status == kAudioHardwareBadObjectError { tap = 0 }
        }
        if ioProc == nil, let ring {
            PatterRingDestroy(ring)
            self.ring = nil
        }
        // A live HAL callback still owns its context if both detach calls failed.
        if (aggregate != 0 || tap != 0) && retries < 12 {
            queue.asyncAfter(deadline: .now() + 5) { self.release(on: queue, retries: retries + 1) }
        }
    }
}

/// Owns one private positive-selection tap. The hardware callback only accesses the C ring.
public final class ProcessAudioCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let validationQueue = DispatchQueue(label: "Patter.validate-source")
    private var hardware: HALResources?
    private let sources: [AudioProcessSource]
    private let diagnostics = ProcessInfo.processInfo.environment["PATTER_CAPTURE_DIAGNOSTICS"] == "1"
    private var rate: Double = 0
    private var outputDevice: AudioObjectID = 0
    private var invalidation: AudioCaptureError?
    private let cancellation: CaptureCancellation
    private let stereo: Bool
    private var timer: DispatchSourceTimer?
    private var lastReadNS: UInt64?
    private var lastProcessCheckNS: UInt64 = 0
    private var watchdog = CaptureWatchdog()

    public var failure: AudioCaptureError? { lock.withLock { invalidation } }
    public var isActive: Bool { lock.withLock { hardware?.started == true } }

    public init(sources: [AudioProcessSource], cancellation: CaptureCancellation = CaptureCancellation(), stereo: Bool = false) throws {
        self.sources = sources
        self.cancellation = cancellation
        self.stereo = stereo
        lock.lock()
        defer { lock.unlock() }
        let hardware = HALResources()
        self.hardware = hardware
        do {
            try setup(hardware)
        } catch {
            trace(error.localizedDescription)
            invalidation = (error as? AudioCaptureError) ?? .sourceChanged
            teardown()
            throw error
        }
    }

    private func validateSources() throws {
        guard !sources.isEmpty else { throw AudioCaptureError.noSources }
        try sources.forEach(AudioSourceCatalog.validate)
    }

    private func trace(_ stage: String) {
        if diagnostics { FileHandle.standardError.write(Data("Patter capture: \(stage)\n".utf8)) }
    }

    private func format(of tap: AudioObjectID) throws -> AudioStreamBasicDescription {
        let format = try property(tap, kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mChannelsPerFrame == (stereo ? 2 : 1), format.mBitsPerChannel == 32,
              format.mBytesPerFrame == (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? 4 : 4 * format.mChannelsPerFrame), (8000...384000).contains(format.mSampleRate)
        else { throw AudioCaptureError.unsupportedFormat }
        return format
    }

    private func setup(_ hardware: HALResources) throws {
        trace("validating selected sources")
        try cancellation.check()
        try validateSources()
        let objects = Array(Set(sources.map(\.objectID)))
        let description = stereo ? CATapDescription(stereoMixdownOfProcesses: objects) : CATapDescription(monoMixdownOfProcesses: objects)
        description.name = "Patter audio source"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        if #available(macOS 26.0, *) { description.isProcessRestoreEnabled = false }
        try cancellation.check()
        trace("creating private tap")
        try checked(AudioHardwareCreateProcessTap(description, &hardware.tap), "Creating the audio tap", "创建音频 tap")

        try cancellation.check()
        let identifier: Unmanaged<CFString>? = try property(hardware.tap, kAudioTapPropertyUID, initial: nil)
        guard let tapUID = identifier?.takeRetainedValue() as String?, !tapUID.isEmpty else {
            throw AudioCaptureError.sourceChanged
        }
        rate = try format(of: hardware.tap).mSampleRate
        let blocks = UInt32(ceil(2 * rate / 1024))
        guard let storage = stereo ? PatterStereoRingCreate(rate, blocks) : PatterRingCreate(rate, blocks) else {
            throw AudioCaptureError.noBuffer
        }
        hardware.ring = storage
        try cancellation.attach(storage)
        if let right = PatterRingChannel(storage, 1) { try cancellation.attach(right) }
        let configuration: [String: Any] = [
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceNameKey: "Patter private audio",
            kAudioAggregateDeviceIsPrivateKey: true,
            // Starting a silent selection must not wait for its first audible sample.
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID]]
        ]
        trace("creating aggregate")
        try checked(AudioHardwareCreateAggregateDevice(configuration as CFDictionary, &hardware.aggregate), "Creating the private audio device", "创建私有音频设备")
        try cancellation.check()
        trace("registering IOProc")
        try checked(PatterInstallIOProc(hardware.aggregate, storage, &hardware.ioProc), "Registering the audio callback", "注册音频回调")
        let system = AudioObjectID(kAudioObjectSystemObject)
        outputDevice = try property(system, kAudioHardwarePropertyDefaultOutputDevice, initial: UInt32(0))
        try observe(hardware, system, kAudioHardwarePropertyProcessObjectList)
        try observe(hardware, system, kAudioHardwarePropertyDefaultOutputDevice)
        try observe(hardware, hardware.tap, kAudioTapPropertyFormat)
        var alive = address(kAudioDevicePropertyDeviceIsAlive)
        if AudioObjectHasProperty(hardware.aggregate, &alive) {
            try observe(hardware, hardware.aggregate, kAudioDevicePropertyDeviceIsAlive)
        }
        try validateSources()
        try cancellation.check()
        trace("starting aggregate IO")
        try checked(AudioDeviceStart(hardware.aggregate, hardware.ioProc), "Starting system audio", "启动系统音频录制")
        hardware.started = true
        try cancellation.check()
        try validateSources()
        let timer = DispatchSource.makeTimerSource(queue: validationQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.checkDelivery() }
        self.timer = timer
        timer.resume()
        trace("capture started")
    }

    private func observe(_ hardware: HALResources, _ object: AudioObjectID, _ selector: AudioObjectPropertySelector) throws {
        // Removing a HAL listener can synchronize with its delivery. Do not
        // acquire the teardown lock while running on that thread.
        let validation = validationQueue
        hardware.listeners.append(try PropertyListener(object, address(selector)) { [weak self] in
            validation.async { [weak self] in self?.checkChange(selector) }
        })
    }

    private func checkChange(_ selector: AudioObjectPropertySelector) {
        let snapshot = lock.withLock { hardware?.started == true ? hardware : nil }
        guard let resources = snapshot else { return }
        // HAL queries can wait on TCC or a device driver. stop()/read() do not take
        // this queue, and destruction is serialized behind these property queries.
        do {
            if selector == kAudioHardwarePropertyProcessObjectList {
                try validateSources()
            } else if selector == kAudioTapPropertyFormat {
                guard try format(of: resources.tap).mSampleRate == rate else { throw AudioCaptureError.formatChanged }
            } else if selector == kAudioDevicePropertyDeviceIsAlive {
                guard try property(resources.aggregate, selector, initial: UInt32(0)) != 0 else { throw AudioCaptureError.formatChanged }
            } else {
                let current = try property(AudioObjectID(kAudioObjectSystemObject),
                                           kAudioHardwarePropertyDefaultOutputDevice, initial: UInt32(0))
                guard current == outputDevice else { throw AudioCaptureError.formatChanged }
            }
        } catch { failed(error) }
    }

    private func checkDelivery() {
        let now = DispatchTime.now().uptimeNanoseconds
        let recent: Bool? = lock.withLock {
            if cancellation.isCancelled { teardown(); return nil }
            guard let hardware, hardware.started, let ring = hardware.ring else { return nil }
            let buffered = PatterRingHasData(ring) || PatterRingChannel(ring, 1).map { PatterRingHasData($0) } == true
            return buffered || lastReadNS.map { now >= $0 && now - $0 < 2_000_000_000 } == true
        }
        guard let recent else { return }
        if recent { _ = watchdog.stalled(at: now, outputRunning: true, receivedFrames: true); return }
        do {
            try validateSources()
            let output = try sources.contains { source in
                try property(source.objectID, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0)) != 0
            }
            if watchdog.stalled(at: now, outputRunning: output, receivedFrames: false) {
                throw AudioCaptureError.noCallbacks
            }
        } catch { failed(error) }
    }

    private func failed(_ error: Error) {
        lock.withLock {
            guard hardware != nil else { return }
            invalidation = (error as? AudioCaptureError) ?? .sourceChanged
            teardown()
        }
    }

    /// Returns at most one hardware block. Drain until nil from a serial consumer.
    public func read(maxFrames: Int = 4096, channel: Int = 0) -> CapturedPCM? {
        lock.withLock {
            if cancellation.isCancelled { teardown(); return nil }
            guard let hardware, hardware.started, maxFrames > 0, let root = hardware.ring,
                  let lane = UInt32(exactly: channel), let ring = PatterRingChannel(root, lane) else { return nil }
            if PatterRingFormatChanged(root) {
                invalidation = .formatChanged
                teardown()
                return nil
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if PatterRingHasData(ring) {
                var start: UInt64 = 0
                var time: UInt64 = 0
                var gap: UInt64 = 0
                let capacity = min(1024, maxFrames)
                let samples = Array<Float>(unsafeUninitializedCapacity: capacity) { buffer, initialized in
                    initialized = Int(PatterRingRead(ring, buffer.baseAddress, UInt32(capacity), &start, &time, &gap))
                }
                guard !samples.isEmpty else { return nil }
                if cancellation.isCancelled { teardown(); return nil }
                lastReadNS = now
                // Drain remaining buffered words before tearing down if a source exited right after speaking.
                let anyBuffered = PatterRingHasData(root) || PatterRingChannel(root, 1).map { PatterRingHasData($0) } == true
                if !anyBuffered && now - lastProcessCheckNS >= 250_000_000 {
                    lastProcessCheckNS = now
                    if !sources.allSatisfy({ PatterProcessStart($0.pid) == $0.processStart }) {
                        invalidation = .sourceChanged
                        teardown()
                    }
                }
                return CapturedPCM(samples: samples, sampleRate: rate, hostTime: time, sampleStart: start, droppedFrames: gap)
            }
            let anyBuffered = PatterRingHasData(root) || PatterRingChannel(root, 1).map { PatterRingHasData($0) } == true
            if !anyBuffered && now - lastProcessCheckNS >= 250_000_000 {
                lastProcessCheckNS = now
                if !sources.allSatisfy({ PatterProcessStart($0.pid) == $0.processStart }) {
                    invalidation = .sourceChanged
                    teardown()
                }
            }
            return nil
        }
    }

    public func discardChannel(_ channel: Int) {
        lock.withLock {
            guard let root = hardware?.ring, let lane = UInt32(exactly: channel),
                  let input = PatterRingChannel(root, lane) else { return }
            PatterRingDiscard(input)
        }
    }

    public func stop() { lock.withLock { teardown() } }

    private func teardown() {
        guard let hardware else { return }
        timer?.cancel()
        timer = nil
        if let ring = hardware.ring {
            for input in [ring, PatterRingChannel(ring, 1)].compactMap({ $0 }) {
                PatterRingDiscard(input)
                cancellation.detach(input)
            }
        }
        self.hardware = nil
        let queue = validationQueue
        queue.async { hardware.release(on: queue) }
    }

    deinit { teardown() }
}
