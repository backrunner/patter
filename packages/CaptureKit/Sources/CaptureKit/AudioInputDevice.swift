import CoreAudio
import Foundation

public struct AudioInputDevice: Identifiable, Hashable, Sendable {
    public let deviceID: AudioObjectID
    public let uid: String
    public let name: String
    public let channelCount: Int
    public let sampleRate: Double
    public let isDefaultInput: Bool
    public var id: AudioObjectID { deviceID }

    public init(deviceID: AudioObjectID, uid: String, name: String, channelCount: Int, sampleRate: Double, isDefaultInput: Bool) {
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.channelCount = channelCount
        self.sampleRate = sampleRate
        self.isDefaultInput = isDefaultInput
    }
}

func scopedAddress(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func scopedProperty<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope, initial: T) throws -> T {
    var value = initial
    var key = scopedAddress(selector, scope: scope)
    var size = UInt32(MemoryLayout<T>.size)
    try withUnsafeMutableBytes(of: &value) { bytes in
        try checked(AudioObjectGetPropertyData(object, &key, 0, nil, &size, bytes.baseAddress!),
                    "Reading the audio device property", "读取音频设备属性")
    }
    guard size == UInt32(MemoryLayout<T>.size) else { throw AudioCaptureError.sourceChanged }
    return value
}

public enum AudioInputCatalog {
    public static func devices() throws -> [AudioInputDevice] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let defaultInput = (try? property(system, kAudioHardwarePropertyDefaultInputDevice, initial: AudioObjectID(0))) ?? 0
        var key = address(kAudioHardwarePropertyDevices)
        for attempt in 0..<3 {
            var size: UInt32 = 0
            try checked(AudioObjectGetPropertyDataSize(system, &key, 0, nil, &size),
                        "Listing audio input devices", "枚举音频输入设备")
            guard size > 0 else { return [] }
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            let status = ids.withUnsafeMutableBytes {
                AudioObjectGetPropertyData(system, &key, 0, nil, &size, $0.baseAddress!)
            }
            if status == kAudioHardwareBadPropertySizeError && attempt < 2 { continue }
            try checked(status, "Listing audio input devices", "枚举音频输入设备")
            return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size)
                .compactMap { inspect($0, defaultInput: defaultInput) }
                .sorted {
                    if $0.isDefaultInput != $1.isDefaultInput { return $0.isDefaultInput }
                    return ($0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending)
                        || ($0.name == $1.name && $0.uid < $1.uid)
                }
        }
        throw AudioCaptureError.sourceChanged
    }

    static func inputChannelCount(of deviceID: AudioObjectID) -> Int {
        var key = scopedAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &key, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &key, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func inspect(_ deviceID: AudioObjectID, defaultInput: AudioObjectID) -> AudioInputDevice? {
        guard deviceID != 0 else { return nil }
        // Skip hidden/private aggregate devices created by Patter or system taps.
        var hiddenKey = address(kAudioDevicePropertyIsHidden)
        if AudioObjectHasProperty(deviceID, &hiddenKey),
           (try? property(deviceID, kAudioDevicePropertyIsHidden, initial: UInt32(0))) == 1 {
            return nil
        }
        if (try? property(deviceID, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0))) == 0 {
            return nil
        }
        let channels = inputChannelCount(of: deviceID)
        guard channels > 0 else { return nil }
        guard let uidRef: Unmanaged<CFString> = try? property(deviceID, kAudioDevicePropertyDeviceUID, initial: nil),
              let nameRef: Unmanaged<CFString> = try? property(deviceID, kAudioObjectPropertyName, initial: nil) else {
            return nil
        }
        let uid = uidRef.takeRetainedValue() as String
        let name = nameRef.takeRetainedValue() as String
        guard !uid.isEmpty, !name.isEmpty, name != "Patter private audio" else { return nil }
        let rate = (try? scopedProperty(deviceID, kAudioDevicePropertyNominalSampleRate,
                                        scope: kAudioObjectPropertyScopeGlobal, initial: Double(0))) ?? 48_000
        let validRate = (8000...384000).contains(rate) ? rate : 48_000
        return AudioInputDevice(deviceID: deviceID, uid: uid, name: name, channelCount: channels,
                                sampleRate: validRate, isDefaultInput: deviceID == defaultInput)
    }

    static func validate(_ device: AudioInputDevice) throws {
        guard let alive = try? property(device.deviceID, kAudioDevicePropertyDeviceIsAlive, initial: UInt32(0)),
              alive != 0,
              let uidRef: Unmanaged<CFString> = try? property(device.deviceID, kAudioDevicePropertyDeviceUID, initial: nil),
              (uidRef.takeRetainedValue() as String) == device.uid,
              inputChannelCount(of: device.deviceID) > 0 else {
            throw AudioCaptureError.sourceChanged
        }
    }
}
