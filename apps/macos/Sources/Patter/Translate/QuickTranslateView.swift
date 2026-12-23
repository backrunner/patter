import AppKit
import PatterLanguageKit
import SwiftUI

/// Type or receive text on top, read its translation below.
struct QuickTranslateView: View {
    @ObservedObject var model: QuickTranslator
    /// The floating window supplies these; the Translate page leaves them out.
    var onReplace: (() -> Void)? = nil
    var onConnections: () -> Void = {}
    @AppStorage("screenTargetLanguage") private var primary = PatterLanguages.localTarget
    @AppStorage(TranslationDirection.secondKey) private var second = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            languages
            TextField(l("Type or paste text", "输入或粘贴文字"), text: $model.input, axis: .vertical)
                .textFieldStyle(.plain).font(.title3).lineLimit(1...8).focused($focused)
                .onChange(of: model.input) { _, _ in model.edited() }
                .onSubmit { model.refresh() }
                .accessibilityLabel(l("Text to translate", "要翻译的文字"))
            Divider()
            result
            footer
        }
        .onAppear { focused = true; model.refreshEngine() }
        .onChange(of: primary) { _, _ in model.refresh() }
        .onChange(of: second) { _, _ in model.refresh() }
    }

    private var languages: some View {
        HStack(spacing: 8) {
            Picker(l("From", "源语言"), selection: $model.source) {
                Text(detectedTitle).tag("")
                Divider()
                ForEach(PatterLanguages.choices, id: \.key) { Text($0.title).tag($0.key) }
                if !model.source.isEmpty, !PatterLanguages.choices.contains(where: { $0.key == model.source }) {
                    Text(PatterLanguages.title(for: model.source)).tag(model.source)
                }
            }
            Button { model.swap() } label: { Image(systemName: "arrow.left.arrow.right") }
                .buttonStyle(.borderless).disabled(model.direction == nil)
                .help(l("Swap languages", "交换语言")).accessibilityLabel(l("Swap languages", "交换语言"))
            Picker(l("To", "目标语言"), selection: $model.target) {
                Text(automaticTitle).tag("")
                Divider()
                ForEach(PatterLanguages.targets, id: \.key) { Text($0.title).tag($0.key) }
                if !model.target.isEmpty, !PatterLanguages.targets.contains(where: { $0.key == model.target }) {
                    Text(PatterLanguages.title(for: model.target)).tag(model.target)
                }
            }
            Spacer(minLength: 0)
        }
        .labelsHidden().fixedSize(horizontal: false, vertical: true)
    }
    private var detectedTitle: String {
        guard model.source.isEmpty, let source = model.direction?.source else { return l("Detect language", "自动检测") }
        return l("Detected: ", "检测到：") + PatterLanguages.title(for: PatterLanguages.targets.first {
            LanguageDetection.languageName($0.key) == LanguageDetection.languageName(source) }?.key ?? source)
    }
    private var automaticTitle: String {
        if model.target.isEmpty, let direction = model.direction { return PatterLanguages.title(for: direction.target) }
        return PatterLanguages.title(for: primary) + " ⇄ " + PatterLanguages.title(for: TranslationDirection.second(for: primary))
    }

    @ViewBuilder private var result: some View {
        if let issue = model.issue {
            VStack(alignment: .leading, spacing: 8) {
                Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if model.needsAccessibility { accessibilityButton }
            }
        } else if model.output.isEmpty {
            HStack(spacing: 8) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.busy ? l("Translating…", "正在翻译…") : l("The translation appears here.", "译文会显示在这里。")).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 24)
        } else {
            ScrollView {
                Text(model.output).font(.title3).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, ScreenReader.readsRightToLeft(model.output) ? .rightToLeft : .leftToRight)
                    .opacity(model.busy ? 0.7 : 1)
            }
            .frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(l("Translation", "译文"))
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.needsAccessibility, model.issue == nil {
                HStack {
                    Text(l("Translated the clipboard. Allow Accessibility to read selected text directly.", "已翻译剪贴板。允许「辅助功能」后可直接读取选中文字。"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    accessibilityButton.controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                if let engine = model.engine {
                    Button(action: onConnections) {
                        Label([engine.title, engine.model].filter { !$0.isEmpty }.joined(separator: " · "), systemImage: engine.icon)
                            .font(.caption).lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(.plain).foregroundStyle(engine.exposure == .thirdParty ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .help(l("Choose where translation runs", "选择翻译在哪里运行"))
                }
                Spacer(minLength: 8)
                switch model.origin {
                case .clipboard: Text(l("From clipboard", "来自剪贴板")).font(.caption).foregroundStyle(.secondary)
                case .selection(let app): Text(app).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                case .typed: EmptyView()
                }
                if let onReplace, model.replacement != nil {
                    Button(l("Replace Selection", "替换原文"), action: onReplace).keyboardShortcut(.return, modifiers: .command)
                        .disabled(model.output.isEmpty || model.busy)
                }
                CopyButton(value: model.output).keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(model.output.isEmpty || model.busy)
            }
        }
    }
    private var accessibilityButton: some View {
        Button(l("Open Accessibility Settings…", "打开辅助功能设置…")) { SelectionSource.requestAccess(); SelectionSource.openSettings() }
    }
}

/// The app's Translate page: the same translator, the user's two languages, and the shortcuts.
struct TranslateView: View {
    @ObservedObject var state: AppState
    @AppStorage("screenTargetLanguage") private var primary = PatterLanguages.localTarget
    @AppStorage(TranslationDirection.secondKey) private var second = ""

    var body: some View {
        Form {
            Section { QuickTranslateView(model: state.quickTranslator, onConnections: { state.page = .connections }).padding(.vertical, 4) }
            Section {
                TranslationLanguagePicker(target: $primary, allowOriginal: false)
                Picker(selection: $second) {
                    Text(l("Automatic", "自动") + " · " + PatterLanguages.title(for: TranslationDirection.defaultSecond(for: primary))).tag("")
                    Divider()
                    ForEach(PatterLanguages.targets.filter { LanguageDetection.languageName($0.key) != LanguageDetection.languageName(primary) }, id: \.key) {
                        Text($0.title).tag($0.key)
                    }
                } label: {
                    SettingsLabel(title: l("Second language", "第二语言"),
                                  detail: l("Text already in your language is translated to this one.", "已是目标语言的文字会译为此语言。"))
                }
            } header: { Text(l("Your languages", "常用语言")) }
            ShortcutsSection()
        }
        .formStyle(.grouped)
    }
}

/// A floating window that takes keystrokes while the user's app stays active, so its
/// selection survives and can be replaced.
@MainActor
final class QuickTranslateWindow: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { close() }
    }
    private let model: QuickTranslator
    private let onConnections: () -> Void
    private var panel: Panel?
    private var top: NSPoint?

    init(model: QuickTranslator, onConnections: @escaping () -> Void) { self.model = model; self.onConnections = onConnections }

    var isVisible: Bool { panel?.isVisible == true }

    static func makeContent(model: QuickTranslator, onReplace: @escaping () -> Void, onConnections: @escaping () -> Void) -> some View {
        QuickTranslateView(model: model, onReplace: onReplace, onConnections: onConnections)
            .padding(.horizontal, 18).padding(.bottom, 14).padding(.top, 14).frame(width: 480)
            .glassSurface(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    func toggle() { if panel?.isKeyWindow == true { close() } else { show(near: nil) } }
    func close() { panel?.close() }

    /// Beside the selection, or in the upper third of the screen for typing.
    func show(near bounds: CGRect?) {
        let panel = self.panel ?? make()
        panel.layoutIfNeeded()
        let size = panel.frame.size
        let pointer = bounds.map { NSPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        let area = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame ?? .zero
        var corner = NSPoint(x: area.midX - size.width / 2, y: area.maxY - area.height * 0.2)
        if let bounds {
            corner = NSPoint(x: bounds.minX, y: bounds.minY - 8)
            // Leave room for a longer translation, or open above the selection.
            if corner.y - 260 < area.minY { corner.y = min(area.maxY, bounds.maxY + 8 + size.height) }
        }
        corner.x = min(max(area.minX + 8, corner.x), area.maxX - size.width - 8)
        corner.y = min(max(area.minY + size.height + 8, corner.y), area.maxY - 8)
        top = corner
        panel.setFrameTopLeftPoint(corner)
        panel.makeKeyAndOrderFront(nil)
    }

    private func make() -> Panel {
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 180), styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
        panel.title = l("Quick Translate", "快速翻译")
        panel.level = .floating
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingController(rootView: Self.makeContent(model: model, onReplace: { [weak self] in self?.replace() },
                                                                  onConnections: { [weak self] in self?.close(); self?.onConnections() }))
        host.sizingOptions = .preferredContentSize
        panel.contentViewController = host
        panel.delegate = self
        self.panel = panel
        return panel
    }
    private func replace() {
        // The source app must have keyboard focus again before it can take a paste.
        panel?.orderOut(nil)
        Task {
            if await model.replaceSelection() { model.clear() } else { panel?.makeKeyAndOrderFront(nil) }
        }
    }
    func windowDidResize(_ notification: Notification) { if let top, let panel, panel.isVisible { panel.setFrameTopLeftPoint(top) } }
    func windowDidMove(_ notification: Notification) { if let panel, NSEvent.pressedMouseButtons != 0 { top = NSPoint(x: panel.frame.minX, y: panel.frame.maxY) } }
    func windowDidResignKey(_ notification: Notification) { panel?.close() }
}
