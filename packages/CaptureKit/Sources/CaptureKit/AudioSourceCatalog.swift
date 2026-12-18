import AppKit
import CAudioBuffer
import CoreAudio

/// The app a process plays for. Browsers and many players emit sound from a nested helper.
public struct AudioApplication: Hashable, Sendable {
    public let bundleID: String
    public let name: String
    /// The app's declared `LSApplicationCategoryType`.
    public var category: String?
    public var path = ""
}

public struct AudioProcessSource: Identifiable, Hashable, Sendable {
    public let objectID: AudioObjectID
    public let pid: Int32
    public let processStart: UInt64
    public let bundleID: String
    public let name: String
    public let isRunningOutput: Bool
    public var isRunningInput = false
    public var application: AudioApplication?
    /// Executable filename of this process (e.g. "mpv" or "QQMusic"), used for process-name rules.
    public var processName = ""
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
    private static let lock = NSLock()
    /// The previous catalog by process. An app keeps its name and category while it runs.
    private static var known: [pid_t: AudioProcessSource] = [:]

    public static func processes() throws -> [AudioProcessSource] {
        let sources = try processObjects().compactMap { try? source($0) }
        lock.withLock { known = Dictionary(sources.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first }) }
        return sources.sorted {
            if $0.isRunningOutput != $1.isRunningOutput { return $0.isRunningOutput }
            return ($0.name, $0.pid) < ($1.name, $1.pid)
        }
    }

    static func processObjects() throws -> [AudioObjectID] {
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
            return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
        }
        throw AudioCaptureError.sourceChanged
    }

    static func source(_ object: AudioObjectID) throws -> AudioProcessSource {
        let pid = try property(object, kAudioProcessPropertyPID, initial: pid_t(0))
        guard pid > 0, pid != getpid() else { throw AudioCaptureError.noSources }
        let birth = PatterProcessStart(pid)
        guard birth != 0 else { throw AudioCaptureError.sourceChanged }
        let bundle = try bundleID(object)
        let output = try property(object, kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))
        let input = (try? property(object, kAudioProcessPropertyIsRunningInput, initial: UInt32(0))) ?? 0
        let previous = lock.withLock { known[pid] }
        let owner = (previous?.processStart == birth ? previous?.application : nil) ?? application(of: pid, started: birth)
        let processName = (previous?.processStart == birth && !(previous?.processName.isEmpty ?? true) ? previous?.processName : nil)
            ?? executableName(of: pid, started: birth) ?? ""
        // A helper is either unnamed or named after its job. Show the app people know.
        let name = owner?.name ?? NSRunningApplication(processIdentifier: pid)?.localizedName
            ?? (!processName.isEmpty ? processName : (bundle.isEmpty ? "PID \(pid)" : bundle))
        return AudioProcessSource(objectID: object, pid: pid, processStart: birth, bundleID: bundle, name: name,
                                  isRunningOutput: output != 0, isRunningInput: input != 0, application: owner,
                                  processName: processName)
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
