import AppKit
import SwiftUI

struct ScreenTranslationView: View {
    @ObservedObject var state: AppState
    @ObservedObject var reader: ScreenTranslation
    @ObservedObject private var selection: SelectionSource
    @AppStorage("screenTargetLanguage") private var target = PatterLanguages.localTarget
    @State private var continuous = false
    @State private var displayID: UInt32?
    @State private var displays = NSScreen.screens
    @State private var regionTitle = WindowShortcuts.Action.captureRegion.combination?.title

    init(state: AppState, reader: ScreenTranslation) {
        self.state = state; self.reader = reader; self.selection = reader.selectionSource
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(l("Capture", "取词范围")) {
                    Picker(l("Display", "显示器"), selection: $displayID) {
                        Text(l("Display under pointer", "指针所在显示器")).tag(UInt32?.none)
                        ForEach(displays, id: \.self) { screen in
                            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                                Text(screen.localizedName).tag(Optional(number.uint32Value))
                            }
                        }
                    }
                    TranslationLanguagePicker(target: $target, allowOriginal: false)
                    Toggle(l("Follow changes", "持续翻译画面变化"), isOn: $continuous)
                    Toggle(l("Show translations over the screen", "将译文覆盖到原文位置"), isOn: $reader.showOverlay)
                        .onChange(of: reader.showOverlay) { _, _ in reader.syncOverlayVisibility() }
                }
                .disabled(reader.busy)
                if !reader.busy && !reader.status.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(reader.status).foregroundStyle(.secondary).textSelection(.enabled)
                        if reader.needsRecordingPermission {
                            Button(l("Open System Settings…", "打开系统设置…")) { SystemPrivacy.screenRecording.openSettings() }
                        }
                        if reader.needsAccessibilityPermission {
                            Button(l("Open System Settings…", "打开系统设置…")) { SystemPrivacy.accessibility.manage() }
                        }
                    }
                }
                Section {
                    LabeledContent(l("Selected text", "选中文字")) {
                        Button(selection.name.map { l("Translate selection in ", "翻译选区 · ") + $0 } ?? l("Translate selection", "翻译选区")) {
                            let window = NSApp.keyWindow
                            reader.readSelectedText(target: target, state: state) {
                                NSApp.activate(ignoringOtherApps: true)
                                window?.makeKeyAndOrderFront(nil)
                            }
                        }.disabled(reader.busy)
                        .help(l("Translate the current selection", "翻译当前选区"))
                    }
                } footer: { SettingsFooter(l("Change shortcuts under Shortcuts.", "可在「快捷键」页更改快捷键。")) }
                if !reader.lines.isEmpty {
                    Section {
                        ForEach(reader.lines) { line in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(line.text).foregroundStyle(.secondary)
                                if let translation = line.translation, translation != line.text { Text(translation).fontWeight(.medium) }
                            }.textSelection(.enabled)
                        }
                    } header: {
                        HStack {
                            Text(l("Recognized text", "识别结果"))
                            Spacer()
                            Button(l("Copy", "复制")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(reader.lines.map { $0.translation ?? $0.text }.joined(separator: "\n"), forType: .string)
                            }.buttonStyle(.borderless)
                            if !reader.busy { Button(l("Dismiss", "关闭结果")) { reader.stop() }.buttonStyle(.borderless) }
                        }
                    }
                }
            }.formStyle(.grouped)
            .floatingBar { actionBar }
        }.onAppear { regionTitle = WindowShortcuts.Action.captureRegion.combination?.title }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in displays = NSScreen.screens }
        .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in
            regionTitle = WindowShortcuts.Action.captureRegion.combination?.title
        }
    }

    /// Capture actions float over the form; while busy they collapse into progress and Stop.
    private var actionBar: some View {
        GlassGroup {
            HStack(spacing: 10) {
                if reader.busy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(reader.status).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .glassSurface(in: Capsule())
                    Spacer()
                    Button { reader.stop() } label: { Label(l("Stop", "停止"), systemImage: "stop.fill") }
                        .glassButtonStyle(prominent: true).tint(.red).controlSize(.large)
                } else {
                    Spacer()
                    Button { reader.capture(area: false, continuous: continuous, displayID: displayID, target: target, state: state) }
                        label: { Label(l("Full Display", "全屏快译"), systemImage: "macwindow") }
                        .glassButtonStyle().controlSize(.large)
                    Button { reader.capture(area: true, continuous: continuous, displayID: displayID, target: target, state: state) }
                        label: { Label(l("Select Region", "框选翻译"), systemImage: "viewfinder") }
                        .glassButtonStyle(prominent: true).controlSize(.large)
                        .windowShortcut(.captureRegion) {
                            reader.capture(area: true, continuous: continuous, displayID: displayID, target: target, state: state)
                        }
                        .help(WindowShortcuts.Action.captureRegion.help("Select a screen region to translate", "框选屏幕区域并翻译", title: regionTitle))
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

}
