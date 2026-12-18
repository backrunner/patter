import CoreAudio
import Foundation

/// A HAL listener that can really be removed. Swift wraps a closure in a new block on every
/// call, so `AudioObjectRemovePropertyListenerBlock` reports success but keeps calling the old
/// one. A C function and a number keep their identity, and a late call finds the number retired.
final class PropertyListener {
    private static let lock = NSLock()
    private static var handlers: [UInt: () -> Void] = [:]
    private static var issued: UInt = 0
    private static let callback: AudioObjectPropertyListenerProc = { _, _, _, client in
        let token = UInt(bitPattern: client)
        lock.withLock { handlers[token] }?()
        return noErr
    }

    private let object: AudioObjectID
    private var key: AudioObjectPropertyAddress
    private let token: UInt

    /// `changed` runs on a HAL thread and must hand its work to a queue.
    init(_ object: AudioObjectID, _ key: AudioObjectPropertyAddress, changed: @escaping () -> Void) throws {
        self.object = object
        self.key = key
        token = Self.lock.withLock {
            Self.issued += 1
            Self.handlers[Self.issued] = changed
            return Self.issued
        }
        try checked(AudioObjectAddPropertyListener(object, &self.key, Self.callback, UnsafeMutableRawPointer(bitPattern: token)),
                    "Observing audio source changes", "监听音频来源变化")
    }

    deinit {
        _ = Self.lock.withLock { Self.handlers.removeValue(forKey: token) }
        AudioObjectRemovePropertyListener(object, &key, Self.callback, UnsafeMutableRawPointer(bitPattern: token))
    }
}

/// Reports when any process starts or stops using audio, without polling.
public final class PlaybackObserver {
    private let queue = DispatchQueue(label: "Patter.playback-events", qos: .utility)
    private let changed: @Sendable () -> Void
    private var system: [PropertyListener] = []
    private var processes: [AudioObjectID: PropertyListener] = [:]
    private var reporting = false

    /// `changed` runs on a background queue, once for each burst of events.
    public init(_ changed: @escaping @Sendable () -> Void) {
        self.changed = changed
        queue.async { [weak self] in self?.connect() }
    }

    private func connect() {
        processes.removeAll()
        let object = AudioObjectID(kAudioObjectSystemObject)
        system = [
            try? PropertyListener(object, address(kAudioHardwarePropertyProcessObjectList)) { [weak self] in
                self?.queue.async { [weak self] in self?.followProcesses(); self?.report() }
            },
            // Listeners do not survive a restart of the audio service.
            try? PropertyListener(object, address(kAudioHardwarePropertyServiceRestarted)) { [weak self] in
                self?.queue.async { [weak self] in self?.connect() }
            }
        ].compactMap { $0 }
        followProcesses()
        report()
    }

    private func followProcesses() {
        guard let current = (try? AudioSourceCatalog.processObjects()).map(Set.init) else { return }
        processes = processes.filter { current.contains($0.key) }
        // The HAL announces a process starting and changing devices, but never
        // kAudioProcessPropertyIsRunningOutput itself. Listen for anything.
        let any = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertySelectorWildcard,
                                             mScope: kAudioObjectPropertyScopeWildcard, mElement: kAudioObjectPropertyElementWildcard)
        for id in current where processes[id] == nil {
            processes[id] = try? PropertyListener(id, any) { [weak self] in
                self?.queue.async { [weak self] in self?.report() }
            }
        }
    }

    private func report() {
        guard !reporting else { return }
        reporting = true
        queue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.reporting = false
            self?.changed()
        }
    }
}
