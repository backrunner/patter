import AppKit
import PatterLanguageKit
import SwiftUI

/// Type or receive text on top, read its translation below.
struct QuickTranslateView: View {
    /// What only the floating window has.
    struct Window {
        var replace: () -> Void = {}
        var close: () -> Void = {}
        static let pinnedKey = "quickWindowPinned"
    }

    @ObservedObject var model: QuickTranslator
    var window: Window? = nil
    var onConnections: () -> Void = {}
    var onRegion: (() -> Void)?
    var onApply: (() -> Void)?
    @AppStorage("screenTargetLanguage") private var primary = PatterLanguages.localTarget
    @AppStorage(TranslationDirection.secondKey) private var second = ""
    @AppStorage(TranslationDirection.learnedKey) private var learned = ""
    @AppStorage(Window.pinnedKey) private var pinned = false
    @State private var copyTitle = WindowShortcuts.Action.copyTranslation.combination?.title
    @State private var applyTitle = WindowShortcuts.Action.applyTranslation.combination?.title
    @FocusState private var focused: Bool
    private var surface: QuickTranslator.VoiceSurface { window == nil ? .page : .window }

    /// The empty floating window is just a place to type. It grows once there is something to show.
    private var expanded: Bool {
        window == nil || model.readingImage || model.issue != nil || !model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                TextField("", text: $model.input, prompt: Text(l("Type or paste text or an image", "输入文字，或粘贴文字、图片")), axis: .vertical)
                    .labelsHidden().multilineTextAlignment(.leading).textFieldStyle(.plain).font(.title3)
                    .lineLimit(1...(model.origin == .typed ? 8 : 4)).focused($focused)
                    .onChange(of: model.input) { _, _ in model.edited() }
                    .onSubmit { model.refresh() }
                    .accessibilityLabel(l("Text to translate", "要翻译的文字"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: model.pasteImage) { Image(systemName: "photo.on.rectangle").font(.title3) }
                    .buttonStyle(QuietButtonStyle()).foregroundStyle(.secondary)
                    .accessibilityLabel(l("Paste Image", "粘贴图片"))
                    .help(l("Translate a copied image or screenshot (⌘V)", "翻译已复制的图片或截图（⌘V）"))
                if model.voiceSettings.available { voiceControls }
            }
            if case let .failed(message, microphoneAccess) = model.voiceState {
                Label(message, systemImage: "exclamationmark.triangle").font(.callout)
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if microphoneAccess {
                    Button(l("Open Microphone Settings…", "打开麦克风设置…")) { SystemPrivacy.openMicrophone() }
                }
            }
            if case let .confirm(profile, _) = model.voiceState {
                HStack {
                    let host = profile.baseURL.host ?? profile.name
                    Text(l("Send audio to \(host) for transcription?", "将录音发送至 \(host) 听写？"))
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(l("Cancel", "取消")) { model.cancelVoice() }.buttonStyle(.bordered)
                    Button(l("Send", "发送")) { model.finishVoice() }.buttonStyle(.borderedProminent)
                }
            }
            if expanded {
                Divider()
                result
                footer
            }
        }
        .translationDrop { result in
            switch result {
            case .success(let image): model.showImage(image)
            case .failure(let error): model.report(error)
            }
        }
        .onAppear {
            focused = model.origin == .typed
            model.refreshEngine()
            reloadShortcuts()
        }
        .onDisappear { model.cancelVoice(from: surface) }
        .onChange(of: model.focusRequests) { _, _ in focused = true }
        .onChange(of: primary) { _, _ in model.refresh() }
        .onChange(of: second) { _, _ in model.refresh() }
        .onChange(of: learned) { _, _ in if model.target.isEmpty { model.refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in
            reloadShortcuts()
        }
    }

    private func reloadShortcuts() {
        copyTitle = WindowShortcuts.Action.copyTranslation.combination?.title
        applyTitle = WindowShortcuts.Action.applyTranslation.combination?.title
    }

    private var voiceControls: some View {
        HStack(spacing: 2) {
            switch model.voiceState {
            case .idle, .failed:
                let title = l("Voice input", "语音输入")
                Button { model.startVoice(from: surface) } label: { Image(systemName: "mic").font(.title3) }
                    .help(l("Record up to 30 seconds with the default microphone", "使用默认麦克风录音，最长 30 秒"))
                    .accessibilityLabel(title)
            case .recording(let start):
                cancelVoiceButton
                Text(start, style: .timer).monospacedDigit().foregroundStyle(.secondary)
                let title = l("Stop recording", "结束录音")
                Button { model.finishVoice() } label: {
                    Image(systemName: "stop.circle.fill").font(.title2).foregroundStyle(.red)
                }
                .help(title).accessibilityLabel(title)
            case .preparing, .transcribing:
                ProgressView().controlSize(.small)
                if case .preparing = model.voiceState {
                    Text(l("Starting…", "正在启动…")).font(.callout)
                } else {
                    Text(l("Transcribing…", "正在听写…")).font(.callout)
                }
                cancelVoiceButton
            case .confirm: EmptyView()
            }
        }
        .buttonStyle(QuietButtonStyle()).foregroundStyle(.secondary)
        .fixedSize().padding(.trailing, -6)
    }
    private var cancelVoiceButton: some View {
        let cancel = l("Cancel voice input", "取消语音输入")
        return Button { model.cancelVoice() } label: { Image(systemName: "xmark.circle") }
            .help(cancel).accessibilityLabel(cancel)
    }

    // MARK: Languages

    private var header: some View {
        HStack(spacing: 4) {
            Menu {
                Picker(l("From", "源语言"), selection: $model.source) {
                    Text(l("Detect language", "自动检测")).tag("")
                    Divider()
                    ForEach(PatterLanguages.choices, id: \.key) { Text($0.title).tag($0.key) }
                    if !model.source.isEmpty, !PatterLanguages.choices.contains(where: { $0.key == model.source }) {
                        Text(PatterLanguages.title(for: model.source)).tag(model.source)
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: { languageLabel(sourceTitle, note: model.source.isEmpty && model.direction?.source != nil ? l("detected", "自动检测") : nil) }
            .accessibilityLabel(l("From", "源语言")).accessibilityValue(sourceTitle)
            Button { model.swap() } label: { Image(systemName: "arrow.left.arrow.right") }
                .buttonStyle(QuietButtonStyle()).disabled(!model.canSwap)
                .help(l("Swap languages", "交换语言")).accessibilityLabel(l("Swap languages", "交换语言"))
            Menu {
                Picker(l("To", "目标语言"), selection: $model.target) {
                    Text(l("Automatic", "自动") + " · " + pairTitle).tag("")
                    Divider()
                    ForEach(PatterLanguages.targets, id: \.key) { Text($0.title).tag($0.key) }
                    if !model.target.isEmpty, !PatterLanguages.targets.contains(where: { $0.key == model.target }) {
                        Text(PatterLanguages.title(for: model.target)).tag(model.target)
                    }
                }.pickerStyle(.inline).labelsHidden()
            } label: { languageLabel(targetTitle, note: adjustedTarget ? l("auto", "自动") : nil) }
            .accessibilityLabel(l("To", "目标语言")).accessibilityValue(targetTitle)
            Spacer(minLength: 8)
            if let window {
                Button { pinned.toggle() } label: { Image(systemName: pinned ? "pin.fill" : "pin").foregroundStyle(pinned ? AnyShapeStyle(Color.patter) : AnyShapeStyle(.secondary)) }
                    .buttonStyle(QuietButtonStyle())
                    .help(pinned ? l("Close when you click elsewhere", "点击其他位置时关闭") : l("Keep open when you click elsewhere", "点击其他位置时保持打开"))
                    .accessibilityLabel(l("Keep open", "保持打开")).accessibilityAddTraits(pinned ? .isSelected : [])
                Button(action: window.close) { Image(systemName: "xmark").foregroundStyle(.secondary) }
                    .buttonStyle(QuietButtonStyle()).help(l("Close (Esc)", "关闭（Esc）")).accessibilityLabel(l("Close", "关闭"))
            }
        }
        .menuStyle(.button).buttonStyle(QuietButtonStyle()).menuIndicator(.hidden)
        // Text inside the quiet buttons lines up with the text below.
        .padding(.leading, -8).padding(.trailing, window == nil ? 0 : -6)
        .fixedSize(horizontal: false, vertical: true)
    }
    private func languageLabel(_ title: String, note: String? = nil) -> some View {
        HStack(spacing: 5) {
            Text(title).fontWeight(.medium)
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
        }.lineLimit(1)
    }
    private var sourceTitle: String {
        guard model.source.isEmpty else { return PatterLanguages.title(for: model.source) }
        guard let source = model.direction?.source else { return l("Detect language", "自动检测") }
        return PatterLanguages.title(for: PatterLanguages.targets.first {
            LanguageDetection.languageName($0.key) == LanguageDetection.languageName(source) }?.key ?? source)
    }
    private var targetTitle: String {
        if let direction = model.direction { return PatterLanguages.title(for: direction.target) }
        return model.target.isEmpty ? pairTitle : PatterLanguages.title(for: model.target)
    }
    private var adjustedTarget: Bool {
        guard let direction = model.direction, !model.target.isEmpty else { return false }
        return model.target != direction.target
    }
    private var pairTitle: String {
        _ = (second, learned)
        return PatterLanguages.title(for: primary) + " ⇄ " + PatterLanguages.title(for: TranslationDirection.second(for: primary, model.defaults))
    }

    // MARK: Result

    @ViewBuilder private var result: some View {
        if let issue = model.issue {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    Text(issue).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    if model.needsAccessibility { accessibilityButton }
                    else if !model.input.isEmpty && model.output.isEmpty { Button(l("Try Again", "重试")) { model.refresh() } }
                    if let onRegion { Button(l("Select Region…", "框选翻译…"), action: onRegion) }
                }
            }
        }
        if model.readingImage {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(l("Reading image…", "正在识别图片…")).foregroundStyle(.secondary)
                Spacer()
                Button(l("Cancel", "取消"), action: model.clear)
            }
        } else if model.output.isEmpty && model.issue == nil {
            HStack(spacing: 8) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.busy ? l("Translating…", "正在翻译…") : l("The translation appears here.", "译文会显示在这里。")).foregroundStyle(.secondary)
            }
            .frame(minHeight: 24)
        } else if !model.output.isEmpty {
            ScrollView {
                Text(model.output).font(.title3.weight(window == nil ? .regular : .medium)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, ScreenReader.readsRightToLeft(model.output) ? .rightToLeft : .leftToRight)
                    .opacity(model.busy ? 0.7 : 1)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(l("Translation", "译文"))
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.needsAccessibility, model.issue == nil {
                HStack {
                    let clipboard = model.origin == .clipboard || model.origin == .image
                    Text((clipboard ? l("Translated the clipboard. ", "已翻译剪贴板。") : "") + SystemPrivacy.selectionInstructions)
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    accessibilityButton.controlSize(.small)
                }
            }
            HStack(spacing: 8) {
                if let engine = model.engine {
                    Button(action: onConnections) {
                        Label(engine.title, systemImage: engine.icon).font(.caption).lineLimit(1).truncationMode(.middle)
                    }
                    .buttonStyle(QuietButtonStyle()).foregroundStyle(engine.exposure == .thirdParty ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .padding(.leading, -8)
                    .help([engine.model, l("Choose where translation runs", "选择翻译在哪里运行")].filter { !$0.isEmpty }.joined(separator: "\n"))
                }
                if let origin { Text(origin).font(.caption).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1).help(origin) }
                Spacer(minLength: 8)
                let apply = window?.replace ?? onApply
                let destination = model.output.isEmpty ? nil : model.destination
                CopyButton(title: l("Copy translation", "复制译文"), value: model.output, shortcut: .copyTranslation)
                    .buttonStyle(TranslationActionStyle(prominent: destination == nil || apply == nil))
                    .labelStyle(.titleAndIcon)
                    .disabled(!model.resultReady)
                    .help(WindowShortcuts.Action.copyTranslation.help("Copy the translation", "复制译文", title: copyTitle))
                if let destination, let apply {
                    let replacing = destination.replacesSelection
                    let app = destination.appName
                    Button(replacing ? l("Replace selection", "替换选区") : l("Insert", "输入"), action: apply)
                        .buttonStyle(TranslationActionStyle(prominent: true))
                        .windowShortcut(.applyTranslation, perform: apply)
                        .disabled(!model.resultReady)
                        .help(replacing
                              ? WindowShortcuts.Action.applyTranslation.help("Replace selected text in \(app)", "用译文替换 \(app) 中的选中文字", title: applyTitle)
                              : WindowShortcuts.Action.applyTranslation.help("Insert the translation into \(app)", "将译文输入到 \(app)", title: applyTitle))
                }
            }
        }
    }
    private var origin: String? {
        switch model.origin {
        case .clipboard: l("From the clipboard", "来自剪贴板")
        case .image: l("Image OCR", "图片识别")
        case .selection(let app): l("From \(app)", "来自 \(app)")
        case .typed: model.destination.map { l("To \($0.appName)", "输入至 \($0.appName)") }
        }
    }
    private var accessibilityButton: some View {
        Button(l("Open System Settings…", "打开系统设置…")) { SystemPrivacy.accessibility.manage() }
    }
}

/// Solid surfaces keep the actions legible even when the panel floats over busy content.
private struct TranslationActionStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .lineLimit(1).fixedSize()
            .padding(.horizontal, 12).frame(minHeight: 30)
            .foregroundStyle(enabled && prominent ? Color.white : Color.primary)
            .background(enabled && prominent ? Color.patter : Color(nsColor: .controlBackgroundColor), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(prominent && enabled ? 0 : 0.24), lineWidth: 1))
            .contentShape(Capsule())
            .opacity(!enabled ? 0.55 : configuration.isPressed ? 0.76 : 1)
    }
}

/// A plain button that only shows its shape under the pointer, so glass isn't stacked on glass.
struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Surface(configuration: configuration) }

    private struct Surface: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .padding(.horizontal, 8).frame(minHeight: 26)
                .contentShape(Capsule())
                .background(Capsule().fill(Color.primary.opacity(configuration.isPressed ? 0.14 : hovering && enabled ? 0.08 : 0)))
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovering = $0 }
        }
    }
}

/// The app's Translate page: the same translator, then how to reach it from other apps.
struct TranslateView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var conflicts = ShortcutConflicts.shared
    @ObservedObject private var selection: SelectionSource
    @AppStorage(SelectionButton.enabledKey) private var mouseButton = false
    @State private var readingSelection = false

    init(state: AppState) {
        self.state = state
        selection = state.screenTranslation.selectionSource
    }
    @AppStorage("screenTargetLanguage") private var primary = PatterLanguages.localTarget
    @AppStorage(TranslationDirection.secondKey) private var second = ""
    @AppStorage(TranslationDirection.learnedKey) private var learned = ""
    @AppStorage(ScreenShortcuts.enabledKey) private var enabled = true
    @State private var keys: [ScreenShortcuts.Action: String] = [:]

    var body: some View {
        Form {
            Section {
                QuickTranslateView(model: state.quickTranslator, onConnections: { state.page = .connections },
                                   onRegion: region, onApply: apply)
                    .padding(.vertical, 4)
                HStack(spacing: 12) {
                    Button(action: translateSelection) { Label(l("Translate selection", "翻译选区"), systemImage: "character.cursor.ibeam") }
                        .disabled(readingSelection)
                    Button(action: region) { Label(l("Select Region…", "框选翻译…"), systemImage: "viewfinder") }
                    Button(action: openImage) { Label(l("Open Image…", "打开图片…"), systemImage: "photo") }
                }.buttonStyle(PatterLinkStyle())
            }
            Section {
                ForEach([ScreenShortcuts.Action.quick, .selection, .rewrite]) { action in
                    LabeledContent(action.title) {
                        HStack(spacing: 6) {
                            if enabled, conflicts.found[action] != nil {
                                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                    .accessibilityLabel(l("Already in use", "已被占用"))
                            }
                            Text(enabled ? keys[action] ?? l("None", "无") : l("Off", "关闭")).foregroundStyle(.secondary)
                        }
                    }
                }
                Toggle(l("Show a Translate button after selecting text", "鼠标划词后显示翻译按钮"), isOn: $mouseButton)
                    .onChange(of: mouseButton) { _, on in if on { SystemPrivacy.accessibility.requestIfNeeded() } }
                HStack {
                    Button(l("Keyboard Settings…", "键盘设置…")) { SystemPrivacy.openKeyboard() }
                    Spacer()
                    Button(l("Change Shortcuts…", "更改快捷键…")) { state.page = .shortcuts }
                }
            } header: { Text(l("From any app", "在任何应用中")) } footer: {
                SettingsFooter(l("Right-click a selection → Services → Translate with Patter. Enable it under Keyboard → Keyboard Shortcuts → Services. If an app has no Services menu, use the shortcut or Select Region.",
                                 "右键选中文字 → 服务 → 用 Patter 翻译。可在「键盘 → 键盘快捷键 → 服务」中启用。应用没有「服务」菜单时，可用快捷键或框选翻译。"))
            }
            Section {
                LabeledContent {
                    Button(l("Change…", "更改…")) { state.page = .languages }
                } label: {
                    let _ = (second, learned)
                    SettingsLabel(title: PatterLanguages.title(for: primary) + " ⇄ " + PatterLanguages.title(for: TranslationDirection.second(for: primary)),
                                  detail: l("Patter picks the direction from the text.", "Patter 会根据文字自动选择翻译方向。"))
                }
            } header: { Text(l("Your languages", "常用语言")) }
        }
        .formStyle(.grouped)
        .onAppear(perform: reload)
        .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in reload() }
    }
    private func openImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        state.quickTranslator.showImage(.file(url))
    }

    private func region() {
        state.screenTranslation.capture(area: true, continuous: false, displayID: nil, target: primary, state: state,
                                        onProblem: { state.page = .screen })
    }

    private func translateSelection() {
        let window = NSApp.keyWindow
        readingSelection = true
        Task {
            defer { readingSelection = false }
            do {
                let item = try await SelectionAccess.grab(selection, excluded: state.blocked)
                state.quickTranslator.show(item.text, origin: .selection(item.appName), app: item.bundle, destination: item.destination)
            } catch {
                state.quickTranslator.clear()
                state.quickTranslator.report(error)
            }
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        }
    }

    private func apply() {
        let window = NSApp.keyWindow
        Task {
            if !(await state.quickTranslator.applyDestination(excluded: state.blocked)) {
                NSApp.activate(ignoringOtherApps: true)
                window?.makeKeyAndOrderFront(nil)
            }
        }
    }

    private func reload() { keys = conflicts.detector.assigned.mapValues(\.title) }
}

/// A floating window that takes keystrokes while the user's app stays active, so its
/// selection survives and can be replaced. The window itself is invisible: only the glass
/// card and its shadow are drawn.
@MainActor
final class QuickTranslateWindow: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        override func cancelOperation(_ sender: Any?) { close() }
    }
    /// Clear space around the card for its shadow.
    static let margin: CGFloat = 32
    static let cardWidth: CGFloat = 460

    private let model: QuickTranslator
    private let excluded: () -> Set<String>
    private let onConnections: () -> Void
    var onRegion: (() -> Void)?
    private var panel: Panel?
    private var returningFocus = false
    /// The card's top left corner, which stays put while the card grows. Above a selection
    /// the bottom stays put instead, so a long translation doesn't cover the original.
    private var top: NSPoint?
    private var bottom: CGFloat?
    private var pinned: Bool { UserDefaults.standard.bool(forKey: QuickTranslateView.Window.pinnedKey) }

    init(model: QuickTranslator, excluded: @escaping () -> Set<String> = { [] }, onConnections: @escaping () -> Void) {
        self.model = model
        self.excluded = excluded
        self.onConnections = onConnections
    }

    var isVisible: Bool { panel?.isVisible == true }
    var isOnScreen: Bool { panel?.occlusionState.contains(.visible) == true }
    var isKeyWindow: Bool { panel?.isKeyWindow == true }

    static func makeContent(model: QuickTranslator, window: QuickTranslateView.Window, onConnections: @escaping () -> Void, onRegion: (() -> Void)? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        return QuickTranslateView(model: model, window: window, onConnections: onConnections, onRegion: onRegion)
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 14).frame(width: cardWidth)
            .glassSurface(in: shape)
            .background(CardShadow(shape: shape))
            .tint(.patter)
            .padding(margin)
    }

    func toggle() { if panel?.isKeyWindow == true { close() } else { show(near: nil) } }
    func close() { panel?.close() }

    /// Beside the selection, or in the upper third of the screen for typing. A pinned card stays where it is.
    func show(near bounds: CGRect?) {
        let panel = self.panel ?? makePanel()
        if !(pinned && panel.isVisible) {
            panel.layoutIfNeeded()
            let pointer = bounds.map { NSPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
            let area = (NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main)?.visibleFrame ?? .zero
            let card = card(of: panel), corner = Self.corner(for: card.size, near: bounds, in: area)
            bottom = bounds.flatMap { corner.y > $0.maxY ? corner.y - card.height : nil }
            place(panel, at: corner)
        }
        panel.makeKeyAndOrderFront(nil)
        // Text that arrived by itself is for reading, so don't select it.
        if model.origin == .typed { model.requestFocus() } else { panel.makeFirstResponder(nil) }
    }

    static func corner(for card: CGSize, near bounds: CGRect?, in area: CGRect) -> NSPoint {
        var corner = NSPoint(x: area.midX - card.width / 2, y: area.maxY - area.height * 0.2)
        if let bounds {
            corner = NSPoint(x: bounds.minX, y: bounds.minY - 8)
            // Leave room for a longer translation, or open above the selection.
            if corner.y - 260 < area.minY { corner.y = min(area.maxY, bounds.maxY + 8 + card.height) }
        }
        corner.x = min(max(area.minX + 8, corner.x), area.maxX - card.width - 8)
        corner.y = min(max(area.minY + card.height + 8, corner.y), area.maxY - 8)
        return corner
    }
    /// Where a card that changed height goes: grown from its fixed edge, and never off the screen.
    static func regrown(_ corner: NSPoint, bottom: CGFloat?, height: CGFloat, in area: CGRect) -> NSPoint {
        let y = bottom.map { $0 + height } ?? corner.y
        return NSPoint(x: corner.x, y: min(max(area.minY + height + 8, y), area.maxY - 8))
    }
    private func card(of panel: NSPanel) -> NSRect { panel.frame.insetBy(dx: Self.margin, dy: Self.margin) }
    private func place(_ panel: NSPanel, at corner: NSPoint) {
        top = corner
        panel.setFrameTopLeftPoint(NSPoint(x: corner.x - Self.margin, y: corner.y + Self.margin))
    }

    private func makePanel() -> Panel {
        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: Self.cardWidth + Self.margin * 2, height: 160),
                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.title = l("Quick Translate", "快速翻译")
        panel.level = .floating
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.hidesOnDeactivate = false; panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let host = NSHostingController(rootView: Self.makeContent(
            model: model, window: .init(replace: { [weak self] in self?.replace() }, close: { [weak self] in self?.close() }),
            onConnections: { [weak self] in self?.close(); self?.onConnections() },
            onRegion: { [weak self] in self?.close(); self?.onRegion?() }))
        host.sizingOptions = .preferredContentSize
        panel.contentViewController = host
        panel.delegate = self
        self.panel = panel
        return panel
    }
    private func replace() {
        // The source app must have keyboard focus again before it can take a paste.
        guard model.resultReady, !returningFocus else { return }
        returningFocus = true
        panel?.orderOut(nil)
        let blocked = excluded()
        Task {
            defer { returningFocus = false }
            guard await model.applyDestination(excluded: blocked) else { panel?.makeKeyAndOrderFront(nil); return }
            if pinned { panel?.orderFrontRegardless() } else { model.clear() }
        }
    }
    func windowDidResize(_ notification: Notification) {
        guard let top, let panel, panel.isVisible else { return }
        let area = (panel.screen ?? NSScreen.main)?.visibleFrame ?? .infinite
        place(panel, at: Self.regrown(top, bottom: bottom, height: card(of: panel).height, in: area))
    }
    func windowDidMove(_ notification: Notification) {
        guard let panel, NSEvent.pressedMouseButtons != 0 else { return }
        let card = card(of: panel)
        top = NSPoint(x: card.minX, y: card.maxY); bottom = nil
    }
    func windowWillClose(_ notification: Notification) { model.windowClosed() }
    func windowDidResignKey(_ notification: Notification) {
        if returningFocus { return }
        // The system microphone prompt temporarily takes focus from this panel.
        if case .preparing = model.voiceState { return }
        if !pinned { panel?.close() }
    }
}

/// A shadow around `shape` and nothing under it, where it would darken the glass. The window's
/// own shadow can't be used: macOS may draw it around the window's square frame.
private struct CardShadow<S: Shape>: View {
    let shape: S
    var body: some View {
        ZStack {
            shape.fill(.black).shadow(color: .black.opacity(0.22), radius: 14, y: 7).shadow(color: .black.opacity(0.10), radius: 2, y: 1)
            shape.fill(.black).blendMode(.destinationOut)
        }
        .compositingGroup()
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
