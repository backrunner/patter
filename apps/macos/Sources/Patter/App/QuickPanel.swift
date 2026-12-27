import AppKit
import SwiftUI

/// Requests from the quick panel that involve windows the app delegate owns.
enum QuickPanelAction {
    case openSettings
    case open(AppState.Page)
    case startCaptions
    case automaticCaptions(Bool)
    case floatingCaptions(visible: Bool)
    case translate(ScreenShortcuts.Action)
    case dismissScreenTranslation
    case quit
}

/// State the quick panel shows that lives outside `AppState`.
@MainActor
final class QuickPanelModel: ObservableObject {
    /// Captions continue in the transcript while the floating window is hidden.
    @Published var floatingHidden = false
    @Published var browserActive = false
    var perform: (QuickPanelAction) -> Void = { _ in }
}

/// The panel under the menu bar icon: start or stop captions, adjust the caption
/// window, start a screen translation, and reach Settings or Quit.
struct QuickPanelView: View {
    @ObservedObject var state: AppState
    @ObservedObject var reader: ScreenTranslation
    @ObservedObject var updater: AppUpdater
    @ObservedObject var model: QuickPanelModel
    @ObservedObject private var conflicts = ShortcutConflicts.shared
    private var style = CaptionStyle()
    @AppStorage("captionClickThrough") private var clickThrough = false
    @AppStorage("captionPositionLocked") private var positionLocked = false
    @AppStorage(ScreenShortcuts.enabledKey) private var shortcuts = true
    @State private var captionTitle = WindowShortcuts.Action.toggleCaptions.combination?.title
    @State private var screenTitles: [ScreenShortcuts.Action: String] = [:]

    init(state: AppState, reader: ScreenTranslation, model: QuickPanelModel) {
        self.state = state
        self.reader = reader
        self.updater = state.updater
        self.model = model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let issue = state.issue { notice(issue) }
            updateBanner
            if conflicts.hasConflicts { shortcutBanner }
            translation
            captions
            if !state.active.isEmpty || !state.latest.isEmpty || model.floatingHidden { captionWindow }
            Divider()
            footer
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 8)
        .frame(width: 320)
        .tint(.patter)
        .onAppear(perform: reloadShortcuts)
        .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in
            reloadShortcuts()
        }
    }

    private func reloadShortcuts() {
        captionTitle = WindowShortcuts.Action.toggleCaptions.combination?.title
        screenTitles = Dictionary(uniqueKeysWithValues: ScreenShortcuts.Action.allCases.compactMap { action in
            action.combination.map { (action, $0.title) }
        })
    }

    @ViewBuilder private var updateBanner: some View {
        switch updater.state {
        case .ready(let version):
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.patter).accessibilityHidden(true)
                Text(l("Update \(version) ready", "更新 \(version) 已就绪"))
                    .font(.callout).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Button(l("Restart", "重启更新")) { Task { await updater.install() } }
                    .controlSize(.small).buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Color.patter.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        case .available(let version):
            Button { model.perform(.open(.general)) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.patter).accessibilityHidden(true)
                    Text(l("Version \(version) available", "发现新版本 \(version)"))
                        .font(.callout).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .background(Color.patter.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
        default:
            EmptyView()
        }
    }

    private var shortcutBanner: some View {
        Button { model.perform(.open(.shortcuts)) } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text(conflicts.totalCount == 1 ? l("1 shortcut is already in use", "1 个快捷键已被占用")
                     : l("\(conflicts.totalCount) shortcuts are already in use", "\(conflicts.totalCount) 个快捷键已被占用"))
                    .font(.callout).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(l("Review shortcuts", "查看快捷键"))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high)
                .frame(width: 34, height: 34).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Patter").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(statusTint).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(statusText).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
        }
    }

    private var captioning: Bool { (!state.active.isEmpty && !state.isSkippingMusic) || reader.busy || model.browserActive }

    private var statusTint: Color {
        if captioning { return .green }
        return state.running || state.automaticCaptions && !state.holdingPlayback ? .orange : Color.secondary.opacity(0.5)
    }

    private var statusText: String {
        var parts: [String] = []
        let count = state.active.count
        if state.isSkippingMusic {
            parts.append(l("Skipping music", "正在跳过音乐"))
        } else if count > 0 {
            parts.append(count == 1 ? l("Captioning 1 source", "正在为 1 路生成字幕") : l("Captioning \(count) sources", "正在为 \(count) 路生成字幕"))
        } else if state.monitoringSystem {
            parts.append(l("Waiting for audio", "正在等待音频"))
        } else if !state.starting.isEmpty {
            parts.append(l("Starting…", "正在启动…"))
        }
        if reader.busy { parts.append(l("Screen translation", "屏幕翻译")) }
        if model.browserActive { parts.append("Chrome") }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        guard state.automaticCaptions else { return l("Captions are off", "字幕未开启") }
        return state.holdingPlayback ? l("Stopped until the next video or call", "已停止，下次播放视频或通话时恢复")
            : l("Waiting for a video or call", "等待播放视频或通话")
    }

    private func notice(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(message).font(.callout).lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
            Button { state.issue = nil } label: { Image(systemName: "xmark").font(.caption.weight(.semibold)) }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .accessibilityLabel(l("Dismiss message", "关闭提示"))
        }
        .padding(10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: Live captions

    private var captions: some View {
        VStack(alignment: .leading, spacing: 6) {
            row(icon: "play.rectangle", title: l("Automatic captions", "自动字幕"),
                detail: l("When a video or call plays", "播放视频或通话时自动开始")) {
                Toggle(l("Automatic captions", "自动字幕"), isOn: Binding(
                    get: { state.automaticCaptions }, set: { model.perform(.automaticCaptions($0)) })).labelsHidden()
                    .toggleStyle(.switch).controlSize(.mini)
            }
            .help(l("Captions start by themselves and stop when the video or call ends.", "字幕会自动开始，并在视频或通话结束后停止。"))
            Button { model.perform(.open(.sources)) } label: {
                HStack(spacing: 10) {
                    rowIcon("waveform")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(l("Sources", "音频来源"))
                        Text(sourceSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(QuickRowStyle())
            .accessibilityLabel(l("Sources", "音频来源")).accessibilityValue(sourceSummary)
            row(icon: "speaker.wave.2", title: l("System audio", "系统声音")) {
                Toggle(l("System audio", "系统声音"), isOn: $state.includeSystem).labelsHidden()
                    .toggleStyle(.switch).controlSize(.mini).disabled(state.running)
            }
            row(icon: "globe", title: l("Translate to", "翻译为")) {
                TranslationLanguagePicker(target: $state.target).labelsHidden().fixedSize().controlSize(.small)
                    .disabled(state.running)
            }
            if !state.target.isEmpty, state.effectiveAlternateTarget != nil {
                row(icon: "arrow.left.arrow.right", title: l("Reverse", "双向互译")) {
                    ReverseTranslationLanguagePicker(primaryTarget: state.target, alternateTarget: $state.alternateTarget)
                        .labelsHidden().fixedSize().controlSize(.small)
                        .disabled(state.running)
                }
            }
            row(icon: "character.bubble", title: l("Native captions", "母语字幕")) {
                Toggle(l("Native captions", "母语字幕"), isOn: $state.allowNativeLanguageCaptions).labelsHidden()
                    .toggleStyle(.switch).controlSize(.mini).disabled(state.running)
            }
            if model.browserActive {
                row(icon: "globe.desk", title: l("Chrome tab captions", "Chrome 标签页字幕")) {
                    Button(l("Stop", "停止")) { BrowserIntegration.stopSessions() }.controlSize(.small)
                }
            }
            if !state.automaticApplications.isEmpty {
                if state.automaticApplications.count == 1, let app = state.automaticApplications.first {
                    Button { state.setAutomaticRule(.never, for: app.bundleID) } label: {
                        HStack(spacing: 10) {
                            rowIcon("nosign")
                            Text(l("Never auto-caption “\(app.name)”", "不再为“\(app.name)”自动出字幕")).lineLimit(1)
                            Spacer(minLength: 4)
                        }
                    }
                    .buttonStyle(QuickRowStyle())
                } else {
                    row(icon: "nosign", title: l("Blacklist active app", "拉黑当前自动来源")) {
                        Menu(l("Never…", "从不…")) {
                            ForEach(state.automaticApplications, id: \.bundleID) { app in
                                Button(l("Never auto-caption “\(app.name)”", "不再为“\(app.name)”自动出字幕")) {
                                    state.setAutomaticRule(.never, for: app.bundleID)
                                }
                            }
                        }.fixedSize().controlSize(.small)
                    }
                }
            }
            Button {
                if state.running { state.stopAll() } else { model.perform(.startCaptions) }
            } label: {
                Label(state.running ? l("Stop Captions", "停止字幕") : l("Start Captions", "开始字幕"),
                      systemImage: state.running ? "stop.fill" : "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .glassButtonStyle(prominent: true).controlSize(.large)
            .tint(state.running ? .red : .patter)
            .windowShortcut(.toggleCaptions) {
                if state.running { state.stopAll() } else { model.perform(.startCaptions) }
            }
            .disabled(!state.running && !state.canStart)
            .help(state.running
                  ? WindowShortcuts.Action.toggleCaptions.help("Stop Captions", "停止字幕", title: captionTitle)
                  : WindowShortcuts.Action.toggleCaptions.help("Start Captions", "开始字幕", title: captionTitle))
            .padding(.top, 4)
        }
        .padding(8)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var sourceSummary: String {
        if !state.active.isEmpty { return state.active.values.sorted().joined(separator: ", ") }
        let names = (state.selected.values.map(\.name) + state.selectedInputs.values.map(\.name)).sorted()
        if !names.isEmpty { return names.joined(separator: ", ") }
        if state.includeSystem { return l("Apps as they start playing", "开始播放的应用") }
        return state.automaticCaptions ? l("Whatever is playing", "正在播放的应用") : l("Choose apps or audio inputs", "选择应用或音频输入")
    }

    // MARK: Caption window

    private var captionWindow: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle(l("Captions", "字幕显示"))
            Picker(l("Show", "显示内容"), selection: style.$layout) {
                ForEach(CaptionLayout.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            HStack(alignment: .top, spacing: 4) {
                QuickToggle(title: l("Floating", "浮窗"), icon: "macwindow", isOn: Binding(
                    get: { !model.floatingHidden }, set: { model.perform(.floatingCaptions(visible: $0)) }))
                    .disabled(state.active.isEmpty)
                    .help(l("Show captions in the floating window. When off, they continue in the transcript.",
                            "在浮窗中显示字幕。关闭后字幕仍写入转写记录。"))
                QuickToggle(title: l("Click-through", "鼠标穿透"), icon: "cursorarrow.rays", isOn: $clickThrough)
                    .help(l("Let clicks pass through the floating captions", "让鼠标点击穿过字幕浮窗"))
                QuickToggle(title: l("Lock", "锁定位置"), icon: "lock.open", onIcon: "lock.fill", isOn: $positionLocked)
                    .help(l("Prevent dragging the captions", "防止拖动字幕浮窗"))
                sizeControl
            }
        }
    }

    private var sizeControl: some View {
        let size = style.$size
        return VStack(spacing: 5) {
            HStack(spacing: 0) {
                Button { size.wrappedValue = max(CaptionStyle.sizeRange.lowerBound, size.wrappedValue - 2) } label: {
                    Image(systemName: "textformat.size.smaller").frame(width: 32, height: 34).contentShape(Rectangle())
                }
                .disabled(size.wrappedValue <= CaptionStyle.sizeRange.lowerBound)
                .accessibilityLabel(l("Smaller captions", "缩小字幕"))
                Divider().frame(height: 16)
                Button { size.wrappedValue = min(CaptionStyle.sizeRange.upperBound, size.wrappedValue + 2) } label: {
                    Image(systemName: "textformat.size.larger").frame(width: 32, height: 34).contentShape(Rectangle())
                }
                .disabled(size.wrappedValue >= CaptionStyle.sizeRange.upperBound)
                .accessibilityLabel(l("Larger captions", "放大字幕"))
            }
            .buttonStyle(.plain)
            .font(.system(size: 13, weight: .medium))
            .background(Capsule().fill(Color.primary.opacity(0.08)))
            Text(verbatim: "\(Int(size.wrappedValue)) pt").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l("Caption size", "字号"))
    }

    // MARK: Translation

    private var translation: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle(l("Translate", "翻译"))
                Spacer()
                if reader.busy || !reader.lines.isEmpty {
                    Button(l("Dismiss", "关闭")) { model.perform(.dismissScreenTranslation) }
                        .buttonStyle(PatterLinkStyle()).font(.caption)
                }
            }
            HStack(spacing: 6) {
                tile(l("Type", "输入"), icon: "keyboard", action: .quick)
                tile(l("Selection", "选中文字"), icon: "character.cursor.ibeam", action: .selection)
                tile(l("Region", "框选"), icon: "viewfinder", action: .region)
                tile(l("Display", "全屏"), icon: "display", action: .display)
            }
        }
    }

    private func tile(_ title: String, icon: String, action: ScreenShortcuts.Action) -> some View {
        Button { model.perform(.translate(action)) } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 16, weight: .medium)).frame(height: 20)
                Text(title).font(.caption).lineLimit(1).minimumScaleFactor(0.8)
                if shortcuts, let keyTitle = screenTitles[action] { Text(verbatim: keyTitle).font(.caption2).foregroundStyle(.tertiary) }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 9)
        }
        .buttonStyle(QuickTileStyle())
        .accessibilityLabel(l("Translate ", "翻译") + title)
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            Button { model.perform(.open(.transcript)) } label: {
                footerRow(l("Transcript", "转写记录"), icon: "text.alignleft", shortcut: "")
            }
            Button { model.perform(.openSettings) } label: {
                footerRow(l("Settings…", "设置…"), icon: "gearshape", shortcut: "⌘,")
            }
            .keyboardShortcut(",", modifiers: .command)
            Button { model.perform(.quit) } label: {
                footerRow(l("Quit Patter", "退出 Patter"), icon: "power", shortcut: "⌘Q")
            }
            .keyboardShortcut("q", modifiers: .command)
        }
        .buttonStyle(QuickRowStyle())
        .padding(.horizontal, -6)
    }

    private func footerRow(_ title: String, icon: String, shortcut: String) -> some View {
        HStack(spacing: 10) {
            rowIcon(icon)
            Text(title)
            Spacer()
            Text(verbatim: shortcut).foregroundStyle(.tertiary).accessibilityHidden(true)
        }
    }

    // MARK: Building blocks

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }

    private func rowIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            .frame(width: 20).accessibilityHidden(true)
    }

    private func row<Trailing: View>(icon: String, title: String, detail: String? = nil, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 10) {
            rowIcon(icon)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 8).frame(minHeight: 28)
    }
}

/// A round on/off button with a caption underneath, like Control Center's.
private struct QuickToggle: View {
    let title: String
    let icon: String
    var onIcon: String? = nil
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        // Unavailable toggles read as off rather than showing a state they cannot change.
        let lit = isOn && enabled
        Button { isOn.toggle() } label: {
            VStack(spacing: 5) {
                Image(systemName: lit ? onIcon ?? icon : icon)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(lit ? Color.white : Color.primary)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(lit ? Color.patter : Color.primary.opacity(0.08)))
                Text(title).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.55)
        .accessibilityRepresentation { Toggle(title, isOn: $isOn) }
    }
}

/// A full-width row that highlights under the pointer, like a menu item.
private struct QuickRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }

    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.12 : hovering && enabled ? 0.07 : 0)))
                .onHover { hovering = $0 }
        }
    }
}

/// A tinted tile for actions, brighter under the pointer.
private struct QuickTileStyle: ButtonStyle {
    var radius: CGFloat = 12
    func makeBody(configuration: Configuration) -> some View { Tile(configuration: configuration, radius: radius) }

    private struct Tile: View {
        let configuration: ButtonStyleConfiguration
        let radius: CGFloat
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.14 : hovering && enabled ? 0.09 : 0.05)))
                .onHover { hovering = $0 }
        }
    }
}
