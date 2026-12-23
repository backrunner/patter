import AppKit
import Carbon
import SwiftUI

/// Every global shortcut, with a warning on each one that something else also uses.
struct ShortcutSettingsView: View {
    @ObservedObject var conflicts: ShortcutConflicts
    @AppStorage(ScreenShortcuts.enabledKey) private var enabled = true
    @StateObject private var recorder = ShortcutRecorder()
    @State private var combinations: [ScreenShortcuts.Action: KeyCombination] = [:]
    @State private var accessible = AXIsProcessTrusted()

    @MainActor init(conflicts: ShortcutConflicts? = nil) { self.conflicts = conflicts ?? .shared }

    private var clashing: [ScreenShortcuts.Action] { ScreenShortcuts.Action.allCases.filter { conflicts.found[$0] != nil } }

    var body: some View {
        Form {
            if enabled, !clashing.isEmpty { warning }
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
            Section {
                row(.region)
                row(.display)
            } header: { Text(l("Screen", "屏幕")) } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    SettingsFooter(l("Click a shortcut, then press new keys. macOS doesn't share every app's shortcuts, so if another app also reacts, choose different keys here.",
                                     "点击快捷键后按下新的按键。macOS 不会提供所有应用的快捷键，如果按下后其他应用也有反应，请在此更换。"))
                    HStack {
                        Spacer()
                        Button(l("Restore Defaults", "恢复默认设置")) { recorder.stop(); ScreenShortcuts.restoreDefaults() }
                            .disabled(!ScreenShortcuts.Action.allCases.contains(where: \.isCustom))
                    }
                }
            }
            .disabled(!enabled)
            if BrowserIntegration.enabled {
                Section(l("In Chrome", "在 Chrome 中")) {
                    LabeledContent(l("Translate the page", "翻译网页")) { Text(verbatim: "⌥A").foregroundStyle(.secondary) }
                    LabeledContent(l("Translate the selection", "翻译选中文字")) { Text(verbatim: "⌥S").foregroundStyle(.secondary) }
                    LabeledContent(l("Replace the selection", "替换选中文字")) { Text(verbatim: "⌥D").foregroundStyle(.secondary) }
                    LabeledContent {
                        CopyButton(title: l("Copy Address", "复制地址"), value: "chrome://extensions/shortcuts")
                    } label: {
                        SettingsLabel(title: l("Change these in Chrome", "在 Chrome 中更改"),
                                      detail: l("Defaults are shown. Chrome manages its own shortcuts.", "此处为默认按键，实际按键由 Chrome 管理。"))
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onDisappear { recorder.stop() }
        .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in recorder.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in accessible = AXIsProcessTrusted() }
    }

    private var warning: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.orange).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(clashing.count == 1 ? l("1 shortcut is already in use", "1 个快捷键已被占用")
                         : l("\(clashing.count) shortcuts are already in use", "\(clashing.count) 个快捷键已被占用")).fontWeight(.semibold)
                    Text(l("Pressing them may do two things at once, or nothing in Patter.", "按下时可能同时触发两个操作，或 Patter 没有反应。"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if clashing.count > 1 {
                    Button(l("Fix All", "全部更换")) { recorder.stop(); conflicts.resolveAll() }.buttonStyle(.borderedProminent)
                        .help(l("Give each one free keys", "为每个快捷键换成未占用的按键"))
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func row(_ action: ScreenShortcuts.Action) -> some View {
        let recording = recorder.action == action
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent {
                HStack(spacing: 6) {
                    Button { recording ? recorder.stop() : recorder.start(action) } label: {
                        Text(recording ? recorder.pending?.keys.title ?? l("Press keys…", "请按下按键…") : combinations[action]?.title ?? l("Add…", "添加…"))
                            .foregroundStyle(recording ? AnyShapeStyle(.patterText) : AnyShapeStyle(.primary)).frame(minWidth: 84)
                    }
                    .accessibilityLabel(l("Change shortcut", "更改快捷键") + " · " + action.title)
                    .accessibilityValue(combinations[action]?.title ?? l("None", "无"))
                    Button { recorder.stop(); action.save(nil) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.borderless).opacity(combinations[action] == nil || recording ? 0 : 1)
                        .disabled(combinations[action] == nil || recording)
                        .help(l("Remove shortcut", "移除快捷键")).accessibilityLabel(l("Remove shortcut", "移除快捷键") + " · " + action.title)
                }
            } label: { SettingsLabel(title: action.title, detail: action.detail, icon: action.icon) }
            if recording, let pending = recorder.pending {
                notice(pending.conflict.message) {
                    if case .action = pending.conflict {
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
            } else if enabled, let conflict = conflicts.found[action] {
                notice(conflict.message) {
                    if let keys = conflicts.detector.suggestion(for: action) {
                        Button(l("Use \(keys.title)", "改用 \(keys.title)")) { recorder.stop(); action.save(keys) }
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
        combinations = conflicts.detector.assigned
        accessible = AXIsProcessTrusted()
    }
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
    struct Pending: Equatable { let keys: KeyCombination; let conflict: ShortcutConflict }
    @Published private(set) var action: ScreenShortcuts.Action?
    @Published private(set) var pending: Pending?
    private var monitor: Any?
    private let detector: () -> ShortcutDetector

    init(detector: (() -> ShortcutDetector)? = nil) { self.detector = detector ?? { ShortcutConflicts.shared.detector } }

    func start(_ action: ScreenShortcuts.Action) {
        stop()
        self.action = action
        ScreenShortcuts.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.action != nil else { return event }
            self.press(event)
            return nil
        }
    }

    func press(_ event: NSEvent) {
        guard let action else { return }
        let bare = event.modifierFlags.isDisjoint(with: [.control, .option, .command])
        if bare, event.keyCode == UInt16(kVK_Escape) { stop(); return }
        if bare, [UInt16(kVK_Delete), UInt16(kVK_ForwardDelete)].contains(event.keyCode) { stop(); action.save(nil); return }
        guard let keys = KeyCombination(event: event) else { NSSound.beep(); return }
        if let conflict = detector().conflict(keys, for: action) { pending = Pending(keys: keys, conflict: conflict) }
        else { stop(); action.save(keys) }
    }

    /// Use the taken keys after all. Another Patter action gives them up.
    func accept() {
        guard let action, let pending else { return }
        stop()
        if case .action(let other) = pending.conflict { other.save(nil) }
        action.save(pending.keys)
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        pending = nil
        guard action != nil else { return }
        action = nil
        ScreenShortcuts.isRecording = false
    }
}
