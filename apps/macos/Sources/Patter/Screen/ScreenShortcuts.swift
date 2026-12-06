import AppKit
import Carbon

/// Registers explicit key combinations without installing an event tap.
@MainActor
final class ScreenShortcuts {
    static let didChange = Notification.Name("app.patter.screen-shortcuts")
    private var handler: EventHandlerRef?
    private var hotKeys: [EventHotKeyRef] = []
    enum Action { case region, display, selection }
    private let perform: (Action) -> Void
    init(perform: @escaping (Action) -> Void) { self.perform = perform }

    func configure(enabled: Bool) throws {
        invalidate()
        guard enabled else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, user in
            guard let event, let user else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr, id.signature == 0x50745472 else {
                return OSStatus(eventNotHandledErr)
            }
            let owner = Unmanaged<ScreenShortcuts>.fromOpaque(user).takeUnretainedValue()
            let action: Action
            switch id.id {
            case 1: action = .region
            case 2: action = .display
            case 3: action = .selection
            default: return OSStatus(eventNotHandledErr)
            }
            Task { @MainActor in owner.perform(action) }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard installed == noErr else { throw PatterError(l("Could not register shortcuts.", "无法注册快捷键。")) }
        for (index, key) in [kVK_ANSI_R, kVK_ANSI_F, kVK_ANSI_T].enumerated() {
            var reference: EventHotKeyRef?
            let id = EventHotKeyID(signature: 0x50745472, id: UInt32(index+1))
            let code = RegisterEventHotKey(UInt32(key), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &reference)
            guard code == noErr, let reference else {
                invalidate()
                throw PatterError(l("A screen translation shortcut is already in use.", "屏幕翻译快捷键已被其他应用占用。"))
            }
            hotKeys.append(reference)
        }
    }
    func invalidate() {
        for reference in hotKeys { UnregisterEventHotKey(reference) }
        hotKeys.removeAll()
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }
}
