import AppKit
import CAudioBuffer
import CoreAudio

public struct AudioProcessSource: Identifiable, Hashable, Sendable {
    public let objectID: AudioObjectID
    public let pid: Int32
    public let processStart: UInt64
    public let bundleID: String
    public let name: String
    public let isRunningOutput: Bool
    public var id: AudioObjectID { objectID }

    func matchesIdentity(pid: Int32, start: UInt64, bundle: String) -> Bool {
        self.pid == pid && processStart == start && bundleID == bundle
    }
}

func captureText(_ english: String, _ chinese: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
}

public enum AudioCaptureError: Error, LocalizedError, Sendable {
    case operation(String, OSStatus)
    case permission(String, OSStatus)
    case noSources, sourceChanged, formatChanged, unsupportedFormat, noBuffer, noCallbacks

    public var errorDescription: String? {
        switch self {
        case let .operation(action, code):
            return captureText("\(action) failed (Core Audio \(code)).", "\(action)失败（Core Audio \(code)）。")
        case let .permission(action, code):
            return captureText("\(action) requires system audio recording access. Check Privacy & Security in System Settings (\(code)).",
                               "\(action)需要系统音频录制授权。请在系统设置的隐私与安全性中检查权限（\(code)）。")
        case .noSources: return captureText("Select an identifiable audio process.", "请选择可识别的音频进程。")
        case .sourceChanged: return captureText("The audio process exited or changed identity. Select it again.", "音频进程已退出或身份已变更，请重新选择来源。")
        case .formatChanged: return captureText("The audio device or format changed. Restart this source.", "音频设备或采样格式已变更，请重新开始此来源。")
        case .unsupportedFormat: return captureText("The audio tap did not supply the requested Float32 channel format.", "音频 tap 没有提供所选声道的 Float32 格式。")
        case .noCallbacks:
            return captureText("The source reports playback, but no audio frames arrived. Check system audio recording access and restart this source.",
                               "来源正在播放，但没有收到音频帧。请检查系统音频录制权限，并重新开始此来源。")
        case .noBuffer: return captureText("Unable to allocate the audio buffer.", "无法分配音频缓冲区。")
        }
    }
}

func checked(_ status: OSStatus, _ english: String, _ chinese: String) throws {
    guard status != noErr else { return }
    let operation = captureText(english, chinese)
    if status == kAudioDevicePermissionsError || status == -54 {
        throw AudioCaptureError.permission(operation, status)
    }
    throw AudioCaptureError.operation(operation, status)
}

func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                 initial: T) throws -> T {
    var value = initial
    var key = address(selector)
    var size = UInt32(MemoryLayout<T>.size)
    try withUnsafeMutableBytes(of: &value) { bytes in
        try checked(AudioObjectGetPropertyData(object, &key, 0, nil, &size, bytes.baseAddress!), "Reading the audio property", "读取音频属性")
    }
    guard size == UInt32(MemoryLayout<T>.size) else { throw AudioCaptureError.sourceChanged }
    return value
}

public enum AudioSourceCatalog {
    public static func processes() throws -> [AudioProcessSource] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var key = address(kAudioHardwarePropertyProcessObjectList)
        // The process list can grow between the size query and the data query.
        for attempt in 0..<3 {
            var size: UInt32 = 0
            try checked(AudioObjectGetPropertyDataSize(system, &key, 0, nil, &size), "Listing audio processes", "枚举音频进程")
            guard size > 0 else { return [] }
            var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
            let status = ids.withUnsafeMutableBytes {
                AudioObjectGetPropertyData(system, &key, 0, nil, &size, $0.baseAddress!)
            }
            if status == kAudioHardwareBadPropertySizeError && attempt < 2 { continue }
            try checked(status, "Listing audio processes", "枚举音频进程")
            return ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size)
                .compactMap { try? source($0) }
                .sorted {
                    if $0.isRunningOutput != $1.isRunningOutput { return $0.isRunningOutput }
                    return ($0.name, $0.pid) < ($1.name, $1.pid)
                }
        }
        throw AudioCaptureError.sourceChanged
    }

    static func source(_ object: AudioObjectID) throws -> AudioProcessSource {
        let pid = try property(object, kAudioProcessPropertyPID, initial: pid_t(0))
        guard pid > 0, pid != getpid() else { throw AudioCaptureError.noSources }
        let birth = PatterProcessStart(pid)
        guard birth != 0 else { throw AudioCaptureError.sourceChanged }
        let bundle = try bundleID(object)
        let active = try property(object, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))
        let application = NSRunningApplication(processIdentifier: pid)
        let name = application?.localizedName ?? (bundle.isEmpty ? "PID \(pid)" : bundle)
        return AudioProcessSource(objectID: object, pid: pid, processStart: birth,
                                  bundleID: bundle, name: name, isRunningOutput: active != 0)
    }

    static func bundleID(_ object: AudioObjectID) throws -> String {
        let bundle: Unmanaged<CFString>? = try property(object, kAudioProcessPropertyBundleID, initial: nil)
        return bundle?.takeRetainedValue() as String? ?? ""
    }

    static func validate(_ source: AudioProcessSource) throws {
        do {
            let pid = try property(source.objectID, kAudioProcessPropertyPID, initial: pid_t(0))
            let bundle = try bundleID(source.objectID)
            guard source.matchesIdentity(pid: pid, start: PatterProcessStart(pid), bundle: bundle) else {
                throw AudioCaptureError.sourceChanged
            }
        } catch let error as AudioCaptureError {
            if case .permission = error { throw error }
            throw AudioCaptureError.sourceChanged
        }
    }
}
