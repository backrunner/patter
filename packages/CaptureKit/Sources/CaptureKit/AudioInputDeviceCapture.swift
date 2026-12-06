import AVFoundation
import CAudioBuffer
import CoreAudio
import Foundation

private final class InputHALResources {
    var deviceID: AudioObjectID = 0
    var ioProc: AudioDeviceIOProcID?
    var ring: OpaquePointer?
    var started = false
    var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    func release(on queue: DispatchQueue, watchQueue: DispatchQueue) {
        for (object, key, listener) in listeners {
            var key = key
            AudioObjectRemovePropertyListenerBlock(object, &key, watchQueue, listener)
        }
        listeners.removeAll()
        if started, deviceID != 0 {
            AudioDeviceStop(deviceID, ioProc)
            started = false
        }
        if let ioProc, deviceID != 0 {
            let status = AudioDeviceDestroyIOProcID(deviceID, ioProc)
            if status == noErr || status == kAudioHardwareBadObjectError || status == kAudioHardwareBadDeviceError {
                self.ioProc = nil
            }
        }
        if ioProc == nil, let ring {
            PatterRingDestroy(ring)
            self.ring = nil
        }
        if ioProc != nil {
            queue.asyncAfter(deadline: .now() + 5) { self.release(on: queue, watchQueue: watchQueue) }
        }
    }
}

/// Captures directly from a hardware or virtual Core Audio input device.
/// Multiple instances can run simultaneously on different microphones, USB interfaces,
/// or virtual loopback inputs alongside macOS process taps.
public final class AudioInputDeviceCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let watchQueue = DispatchQueue(label: "Patter.audio-input-events")
    private let validationQueue = DispatchQueue(label: "Patter.validate-input")
    private var hardware: InputHALResources?
    private let device: AudioInputDevice
    private var rate: Double = 0
    private var invalidation: AudioCaptureError?
    private let cancellation: CaptureCancellation
    private let stereo: Bool

    public var failure: AudioCaptureError? { lock.withLock { invalidation } }
    public var isActive: Bool { lock.withLock { hardware?.started == true } }

    public init(device: AudioInputDevice, cancellation: CaptureCancellation = CaptureCancellation(), stereo: Bool = false) throws {
        self.device = device
        self.cancellation = cancellation
        self.stereo = stereo
        try Self.ensureMicrophonePermission(cancellation: cancellation)
        lock.lock()
        defer { lock.unlock() }
        let hardware = InputHALResources()
        self.hardware = hardware
        do {
            try setup(hardware)
        } catch {
            invalidation = (error as? AudioCaptureError) ?? .sourceChanged
            teardown()
            throw error
        }
    }

    private static func ensureMicrophonePermission(cancellation: CaptureCancellation) throws {
        try cancellation.check()
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return
        case .denied, .restricted:
            throw AudioCaptureError.permission(captureText("Microphone access", "麦克风访问"), kAudioDevicePermissionsError)
        case .notDetermined:
            let semaphore = DispatchSemaphore(value: 0)
            let box = LockedBool()
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                box.set(granted)
                semaphore.signal()
            }
            semaphore.wait()
            try cancellation.check()
            guard box.get() else {
                throw AudioCaptureError.permission(captureText("Microphone access", "麦克风访问"), kAudioDevicePermissionsError)
            }
        @unknown default:
            throw AudioCaptureError.permission(captureText("Microphone access", "麦克风访问"), kAudioDevicePermissionsError)
        }
    }

    private func inputFormat(of deviceID: AudioObjectID) throws -> AudioStreamBasicDescription {
        let format = try scopedProperty(deviceID, kAudioDevicePropertyStreamFormat,
                                        scope: kAudioDevicePropertyScopeInput,
                                        initial: AudioStreamBasicDescription())
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              format.mBitsPerChannel == 32,
              (8000...384000).contains(format.mSampleRate) else {
            throw AudioCaptureError.unsupportedFormat
        }
        return format
    }

    private func setup(_ hardware: InputHALResources) throws {
        try cancellation.check()
        try AudioInputCatalog.validate(device)
        let channels = AudioInputCatalog.inputChannelCount(of: device.deviceID)
        if stereo && channels < 2 { throw AudioCaptureError.unsupportedFormat }

        let format = try inputFormat(of: device.deviceID)
        rate = format.mSampleRate
        let blocks = UInt32(ceil(2 * rate / 1024))
        guard let storage = stereo ? PatterStereoRingCreate(rate, blocks) : PatterRingCreate(rate, blocks) else {
            throw AudioCaptureError.noBuffer
        }
        hardware.deviceID = device.deviceID
        hardware.ring = storage
        try cancellation.attach(storage)
        if let right = PatterRingChannel(storage, 1) { try cancellation.attach(right) }

        try checked(PatterInstallInputIOProc(device.deviceID, storage, &hardware.ioProc),
                    "Registering the input audio callback", "注册音频输入回调")
        try observe(hardware, device.deviceID, kAudioDevicePropertyDeviceIsAlive, scope: kAudioObjectPropertyScopeGlobal)
        try observe(hardware, device.deviceID, kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal)
        try observe(hardware, device.deviceID, kAudioDevicePropertyStreamFormat, scope: kAudioDevicePropertyScopeInput)

        try cancellation.check()
        try checked(AudioDeviceStart(device.deviceID, hardware.ioProc),
                    "Starting audio input", "启动音频输入录制")
        hardware.started = true
        try cancellation.check()
        try AudioInputCatalog.validate(device)
    }

    private func observe(_ hardware: InputHALResources, _ object: AudioObjectID,
                         _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) throws {
        var key = scopedAddress(selector, scope: scope)
        let validation = validationQueue
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            validation.async { [weak self] in self?.checkChange(selector) }
        }
        try checked(AudioObjectAddPropertyListenerBlock(object, &key, watchQueue, listener),
                    "Observing audio input device changes", "监听音频输入设备变化")
        hardware.listeners.append((object, key, listener))
    }

    private func checkChange(_ selector: AudioObjectPropertySelector) {
        let active = lock.withLock { hardware?.started == true }
        guard active else { return }
        do {
            try AudioInputCatalog.validate(device)
            if selector == kAudioDevicePropertyNominalSampleRate || selector == kAudioDevicePropertyStreamFormat {
                let updated = try inputFormat(of: device.deviceID)
                guard updated.mSampleRate == rate else { throw AudioCaptureError.formatChanged }
                if stereo && AudioInputCatalog.inputChannelCount(of: device.deviceID) < 2 {
                    throw AudioCaptureError.formatChanged
                }
            }
        } catch {
            failed(error)
        }
    }

    private func failed(_ error: Error) {
        lock.withLock {
            guard hardware != nil else { return }
            invalidation = (error as? AudioCaptureError) ?? .sourceChanged
            teardown()
        }
    }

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
            guard PatterRingHasData(ring) else { return nil }
            var start: UInt64 = 0
            var time: UInt64 = 0
            var gap: UInt64 = 0
            let capacity = min(1024, maxFrames)
            let samples = Array<Float>(unsafeUninitializedCapacity: capacity) { buffer, initialized in
                initialized = Int(PatterRingRead(ring, buffer.baseAddress, UInt32(capacity), &start, &time, &gap))
            }
            guard !samples.isEmpty else { return nil }
            if cancellation.isCancelled { teardown(); return nil }
            return CapturedPCM(samples: samples, sampleRate: rate, hostTime: time, sampleStart: start, droppedFrames: gap)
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
        if let ring = hardware.ring {
            for input in [ring, PatterRingChannel(ring, 1)].compactMap({ $0 }) {
                PatterRingDiscard(input)
                cancellation.detach(input)
            }
        }
        self.hardware = nil
        let queue = validationQueue
        let notifications = watchQueue
        queue.async { hardware.release(on: queue, watchQueue: notifications) }
    }

    deinit { teardown() }
}

private final class LockedBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
    func get() -> Bool { lock.withLock { value } }
}
