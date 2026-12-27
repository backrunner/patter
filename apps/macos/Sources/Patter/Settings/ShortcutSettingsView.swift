import AppKit
import Carbon
import SwiftUI

/// Every global and in-window shortcut, with a warning on each one that something else also uses.
struct ShortcutSettingsView: View {
    @ObservedObject var conflicts: ShortcutConflicts
    @AppStorage(ScreenShortcuts.enabledKey) private var enabled = true
    @StateObject private var recorder = ShortcutRecorder()
    @State private var combinations: [ScreenShortcuts.Action: KeyCombination] = [:]
    @State private var windowCombinations: [WindowShortcuts.Action: KeyCombination] = [:]
    @State private var chromeShortcuts = BrowserShortcuts.synced()
    @State private var browserEnabled = BrowserIntegration.enabled
    @State private var accessible = AXIsProcessTrusted()
    @State private var layoutTick = 0

    @MainActor init(conflicts: ShortcutConflicts? = nil) { self.conflicts = conflicts ?? .shared }

    private var clashingCount: Int {
        (enabled ? conflicts.found.count : 0) + conflicts.windowFound.count
    }
    private var hasCustomShortcuts: Bool {
        ScreenShortcuts.Action.allCases.contains(where: \.isCustom) || WindowShortcuts.Action.allCases.contains(where: \.isCustom)
    }

    var body: some View {
        let _ = layoutTick
        Form {
            if clashingCount > 0 { warning }
            Section {
                Toggle(isOn: $enabled) {
                    SettingsLabel(title: l("Global shortcuts", "全局快捷键"),
                                  detail: l("Work in every app while Patter is open.", "Patter 运行时，可在任何应用中使用。"))
                }
                .onChange(of: enabled) { _, _ in
                    recorder.stop()
                    NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil)
                }
            }
            Section(l("Text", "文字")) {
                row(.quick)
                row(.selection)
                row(.rewrite)
                if !accessible {
                    LabeledContent {
                        Button(l("Allow…", "去允许…")) { SelectionSource.requestAccess(); SystemPrivacy.openAccessibility() }
                    } label: {
                        SettingsLabel(title: l("Accessibility is off", "尚未允许「辅助功能」"),
                                      detail: l("Patter needs it to read and replace selected text. Until then it translates the clipboard.",
                                                "读取和替换选中文字需要此权限；未允许时只翻译剪贴板。"),
                                      icon: "exclamationmark.triangle")
                    }
                }
            }
            .disabled(!enabled)
            Section(l("Screen", "屏幕")) {
                row(.region)
                row(.display)
            }
            .disabled(!enabled)
            Section {
                ForEach(WindowShortcuts.Action.allCases) { windowRow($0) }
            } header: {
                Text(l("In Patter", "在 Patter 窗口中"))
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    SettingsFooter(l("Click a shortcut, then press new keys. macOS doesn't share every app's shortcuts, so if another app also reacts, choose different keys here.",
                                     "点击快捷键后按下新的按键。macOS 不会提供所有应用的快捷键，如果按下后其他应用也有反应，请在此更换。"))
                    HStack {
                        Spacer()
                        Button(l("Restore Defaults", "恢复默认设置")) {
                            recorder.stop()
                            ScreenShortcuts.restoreDefaults(notify: false)
                            WindowShortcuts.restoreDefaults(notify: true)
                        }
                        .disabled(!hasCustomShortcuts)
                    }
                }
            }
            if browserEnabled {
                Section(l("In Chrome", "在 Chrome 中")) {
                    ForEach(BrowserShortcuts.Command.allCases) { command in
                        let text = chromeShortcuts?[command] ?? command.standard
                        LabeledContent(command.title) {
                            Text(text.isEmpty ? l("Not set", "未设置") : text)
                                .foregroundStyle(text.isEmpty ? .tertiary : .secondary)
                        }
                    }
                    LabeledContent {
                        CopyButton(title: l("Copy Address", "复制地址"), value: "chrome://extensions/shortcuts")
                    } label: {
                        SettingsLabel(
                            title: l("Change these in Chrome", "在 Chrome 中更改"),
                            detail: chromeShortcuts != nil
                                ? l("Synced from Chrome. Chrome manages its own shortcuts.", "已从 Chrome 同步，实际按键由 Chrome 管理。")
                                : l("Defaults are shown until Chrome connects. Chrome manages its own shortcuts.", "连接 Chrome 前显示默认按键，实际按键由 Chrome 管理。")
                        )
                    }
                }
            }
        }
        .formStyle(.grouped)
        .background(RecorderWindowObserver(recorder: recorder).frame(width: 0, height: 0).accessibilityHidden(true))
        .onAppear(perform: reload)
        .onDisappear { recorder.stop() }
        .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in reload() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: BrowserIntegration.shortcutsNotification).receive(on: DispatchQueue.main)) { _ in
            UserDefaults.standard.synchronize()
            chromeShortcuts = BrowserShortcuts.synced()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in recorder.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            accessible = AXIsProcessTrusted()
            browserEnabled = BrowserIntegration.enabled
            UserDefaults.standard.synchronize()
            chromeShortcuts = BrowserShortcuts.synced()
        }
    }

    private var warning: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(clashingCount == 1 ? l("1 shortcut is already in use", "1 个快捷键已被占用")
                         : l("\(clashingCount) shortcuts are already in use", "\(clashingCount) 个快捷键已被占用")).fontWeight(.semibold)
                    Text(l("Pressing them may do two things at once, or nothing in Patter.", "按下时可能同时触发两个操作，或 Patter 没有反应。"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if clashingCount > 1 {
                    Button(l("Fix All", "全部更换")) { recorder.stop(); conflicts.resolveAll() }.buttonStyle(.borderedProminent)
                        .help(l("Give each one free keys", "为每个快捷键换成未占用的按键"))
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func row(_ action: ScreenShortcuts.Action) -> some View {
        shortcutRow(
            title: action.title,
            detail: action.detail,
            icon: action.icon,
            current: combinations[action],
            recording: recorder.action == action,
            conflict: enabled ? conflicts.found[action] : nil,
            suggestion: conflicts.detector.suggestion(for: action),
            onRecord: { recorder.action == action ? recorder.stop() : recorder.start(action) },
            onSave: { recorder.stop(); action.save($0) }
        )
    }

    private func windowRow(_ action: WindowShortcuts.Action) -> some View {
        shortcutRow(
            title: action.title,
            detail: action.detail,
            icon: action.icon,
            current: windowCombinations[action],
            recording: recorder.windowAction == action,
            conflict: conflicts.windowFound[action],
            suggestion: conflicts.detector.suggestion(for: action, globalEnabled: enabled),
            onRecord: { recorder.windowAction == action ? recorder.stop() : recorder.start(action) },
            onSave: { recorder.stop(); action.save($0) }
        )
    }

    private func shortcutRow(
        title: String,
        detail: String,
        icon: String,
        current: KeyCombination?,
        recording: Bool,
        conflict: ShortcutConflict?,
        suggestion: KeyCombination?,
        onRecord: @escaping () -> Void,
        onSave: @escaping (KeyCombination?) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledContent {
                HStack(spacing: 6) {
                    Button(action: onRecord) {
                        Text(recording ? recorder.pending?.keys.title ?? l("Press keys…", "请按下按键…") : current?.title ?? l("Add…", "添加…"))
                            .foregroundStyle(recording ? AnyShapeStyle(.patterText) : AnyShapeStyle(.primary)).frame(minWidth: 84)
                    }
                    .accessibilityLabel(l("Change shortcut", "更改快捷键") + " · " + title)
                    .accessibilityValue(current?.title ?? l("None", "无"))
                    Button { onSave(nil) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.borderless).opacity(current == nil || recording ? 0 : 1)
                        .disabled(current == nil || recording)
                        .help(l("Remove shortcut", "移除快捷键")).accessibilityLabel(l("Remove shortcut", "移除快捷键") + " · " + title)
                }
            } label: { SettingsLabel(title: title, detail: detail, icon: icon) }
            if recording, let pending = recorder.pending {
                notice(pending.conflict.message) {
                    if pending.conflict.isPatterAction {
                        Button(l("Move Here", "改用于此处")) { recorder.accept() }
                    } else {
                        Button(l("Use Anyway", "仍然使用")) { recorder.accept() }
                    }
                    Button(l("Cancel", "取消")) { recorder.stop() }
                }
            } else if recording {
                Text(l("Press Delete to remove the shortcut or Escape to cancel. If nothing happens, another app is using those keys.",
                       "按 Delete 移除，按 Esc 取消。如果按下后没有反应，说明其他应用正在使用这组按键。"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.leading, 32)
            } else if let conflict {
                notice(conflict.message) {
                    if let keys = suggestion {
                        Button(l("Use \(keys.title)", "改用 \(keys.title)")) { onSave(keys) }
                    }
                }
            }
        }
    }

    private func notice<Actions: View>(_ message: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            actions().controlSize(.small)
        }
        .padding(.leading, 32)
    }

    private func reload() {
        let detector = conflicts.detector
        combinations = detector.assigned
        windowCombinations = detector.windowAssigned
        browserEnabled = BrowserIntegration.enabled
        chromeShortcuts = BrowserShortcuts.synced()
        accessible = AXIsProcessTrusted()
        layoutTick &+= 1
    }
}

private struct RecorderWindowObserver: NSViewRepresentable {
    final class Probe: NSView {
        weak var recorder: ShortcutRecorder?
        private var tokens: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            clearObservers()
            recorder?.hostWindow = window
            guard let window else { recorder?.stop(); return }
            let center = NotificationCenter.default
            for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
                tokens.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.recorder?.stop() }
                })
            }
        }

        private func clearObservers() {
            for token in tokens { NotificationCenter.default.removeObserver(token) }
            tokens.removeAll()
        }

        deinit { clearObservers() }
    }

    let recorder: ShortcutRecorder
    func makeNSView(context: Context) -> Probe { let v = Probe(frame: .zero); v.recorder = recorder; return v }
    func updateNSView(_ nsView: Probe, context: Context) { nsView.recorder = recorder; recorder.hostWindow = nsView.window }
}

private extension ScreenShortcuts.Action {
    var icon: String {
        switch self {
        case .quick: "keyboard"
        case .selection: "character.cursor.ibeam"
        case .rewrite: "arrow.left.arrow.right.square"
        case .region: "viewfinder"
        case .display: "display"
        }
    }
    var detail: String {
        switch self {
        case .quick: l("A small window for a word or phrase", "用于翻译单词或短句的小窗口")
        case .selection: l("Uses the clipboard when nothing is selected", "没有选中文字时使用剪贴板")
        case .rewrite: l("In the text field you are typing in", "在你正在输入的文本框中直接替换")
        case .region: l("Drag over any part of the screen", "拖动选择屏幕上的任意区域")
        case .display: l("Everything on the display under the pointer", "翻译指针所在显示器上的全部文字")
        }
    }
}

/// Captures the next key press. Free keys are saved at once; taken ones wait for the user to decide.
@MainActor
final class ShortcutRecorder: ObservableObject {
    enum Target: Equatable {
        case global(ScreenShortcuts.Action)
        case window(WindowShortcuts.Action)
    }
    struct Pending: Equatable { let keys: KeyCombination; let conflict: ShortcutConflict }
    @Published private(set) var target: Target?
    @Published private(set) var pending: Pending?
        var action: ScreenShortcuts.Action? {
        if case .global(let action) = target { return action }
        return nil
    }
    var windowAction: WindowShortcuts.Action? {
        if case .window(let action) = target { return action }
        return nil
    }
    weak var hostWindow: NSWindow?
    nonisolated(unsafe) private var monitor: Any?
    private let detector: () -> ShortcutDetector
    private let globalEnabled: () -> Bool

    init(detector: (() -> ShortcutDetector)? = nil, globalEnabled: (() -> Bool)? = nil) {
        self.detector = detector ?? { ShortcutConflicts.shared.detector }
        self.globalEnabled = globalEnabled ?? { ScreenShortcuts.enabled }
    }

    deinit {
        guard let orphanedMonitor = monitor else { return }
        if Thread.isMainThread {
            NSEvent.removeMonitor(orphanedMonitor)
            MainActor.assumeIsolated { ScreenShortcuts.isRecording = false }
        } else {
            Task { @MainActor in
                NSEvent.removeMonitor(orphanedMonitor)
                ScreenShortcuts.isRecording = false
            }
        }
    }

    func start(_ action: ScreenShortcuts.Action) { begin(.global(action)) }
    func start(_ action: WindowShortcuts.Action) { begin(.window(action)) }

    private func begin(_ next: Target) {
        stop()
        target = next
        ScreenShortcuts.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleEventFromMonitorForTesting(event) ?? event
        }
    }

    func handleEventFromMonitorForTesting(_ event: NSEvent) -> NSEvent? {
        guard target != nil else { return event }
        if let host = hostWindow {
            guard host.isVisible, host.isKeyWindow, event.window == nil || event.window === host else {
                stop()
                return event
            }
        }
        return handleMonitorEvent(event)
    }

    private func handleMonitorEvent(_ event: NSEvent) -> NSEvent? {
        let unmodified = event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command])
        if pending != nil, unmodified {
            if event.keyCode == UInt16(kVK_Tab) { return event }
            if [UInt16(kVK_Space), UInt16(kVK_Return)].contains(event.keyCode), hostWindow?.firstResponder is NSButton {
                return event
            }
        }
        press(event)
        return nil
    }

    func press(_ event: NSEvent) {
        guard let target else { return }
        let unmodified = event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command])
        if unmodified, event.keyCode == UInt16(kVK_Escape) { stop(); return }
        if unmodified, [UInt16(kVK_Delete), UInt16(kVK_ForwardDelete)].contains(event.keyCode) {
            stop()
            save(nil, for: target)
            return
        }
        guard let keys = KeyCombination(event: event) else { NSSound.beep(); return }
        let conflict: ShortcutConflict? = switch target {
        case .global(let action): detector().conflict(keys, for: action)
        case .window(let action): detector().conflict(keys, for: action, globalEnabled: globalEnabled())
        }
        if let conflict { pending = Pending(keys: keys, conflict: conflict) }
        else { stop(); save(keys, for: target) }
    }

    /// Use the taken keys after all. Conflicting Patter actions give them up atomically.
    func accept() {
        guard let target, let pending else { return }
        stop()
        if pending.conflict.isPatterAction {
            switch target {
            case .global(let current):
                for other in ScreenShortcuts.Action.allCases where other != current && other.combination == pending.keys {
                    other.save(nil, notify: false)
                }
                for other in WindowShortcuts.Action.allCases where other.combination == pending.keys {
                    other.save(nil, notify: false)
                }
            case .window(let current):
                for other in WindowShortcuts.Action.allCases where other != current && other.scope == current.scope && other.combination == pending.keys {
                    other.save(nil, notify: false)
                }
                if globalEnabled() {
                    for other in ScreenShortcuts.Action.allCases where other.combination == pending.keys {
                        other.save(nil, notify: false)
                    }
                }
            }
        }
        save(pending.keys, for: target)
    }

    private func save(_ keys: KeyCombination?, for target: Target) {
        switch target {
        case .global(let action): action.save(keys)
        case .window(let action): action.save(keys)
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pending = nil
        guard target != nil else { return }
        target = nil
        ScreenShortcuts.isRecording = false
    }
}
