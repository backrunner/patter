import AppKit
import SwiftUI

/// The main window. Content runs under a unified, transparent title bar so the
/// sidebar can float and SwiftUI owns the toolbar items and title.
enum ControlWindow {
    @MainActor static func make(size: NSSize, state: AppState) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Patter"
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        let host = NSHostingController(rootView: ControlView(state: state))
        host.sceneBridgingOptions = [.toolbars, .title]
        window.contentViewController = host
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        return window
    }
}

/// The Patter window: live features on top of the sidebar, settings panes below.
struct ControlView: View {
    @ObservedObject var state: AppState

    var body: some View {
        NavigationSplitView {
            Sidebar(state: state, library: state.library, reader: state.screenTranslation, document: state.documentTranslation, updater: state.updater)
                .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 230)
        } detail: {
            Group {
                switch state.page ?? .translate {
                case .translate: TranslateView(state: state)
                case .sources: SourcesView(state: state)
                case .transcript: TranscriptView(state: state)
                case .screen: ScreenTranslationView(state: state, reader: state.screenTranslation)
                case .documents: DocumentTranslationView(state: state, document: state.documentTranslation)
                case .general: GeneralSettingsView(updater: state.updater)
                case .shortcuts: ShortcutSettingsView()
                case .captions: AppearanceSettingsView()
                case .languages: LanguageSettingsView(state: state)
                case .models: ModelManagementView(library: state.library, running: state.running, online: OnlineModels(state))
                case .connections: ConnectionSettingsView(state: state)
                case .usage: UsageView()
                case .privacy: PrivacySettingsView(state: state)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                if let issue = state.issue {
                    IssueBanner(message: issue) { state.issue = nil }
                        .padding(.horizontal, 16).padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: state.issue)
            .navigationTitle(state.page?.title ?? "Patter")
        }
        .frame(minWidth: 665, minHeight: 385)
        .tint(.patter)
    }
}

private struct Sidebar: View {
    @ObservedObject var state: AppState
    @ObservedObject var library: ModelLibrary
    @ObservedObject var reader: ScreenTranslation
    @ObservedObject var document: DocumentTranslation
    @ObservedObject var updater: AppUpdater
    @ObservedObject private var shortcuts = ShortcutConflicts.shared

    var body: some View {
        List(selection: $state.page) {
            Section {
                ForEach(AppState.Page.workspace) { row($0) }
            }
            Section(l("Settings", "设置")) {
                ForEach(AppState.Page.preferences) { row($0) }
            }
            Section(l("Models & data", "模型与数据")) {
                ForEach(AppState.Page.engine) { row($0) }
            }
        }
    }

    private func row(_ page: AppState.Page) -> some View {
        HStack {
            Label(page.title, systemImage: page.icon)
            Spacer(minLength: 4)
            if activity(page) {
                Circle().fill(.green).frame(width: 7, height: 7)
                    .accessibilityLabel(l("Active", "进行中"))
            } else if page == .models, !library.downloads.isEmpty {
                ModelProgressRing(download: library.downloads.values.first { $0.phase == .downloading } ?? library.downloads.values.first)
                    .help(l("Downloading a model", "正在下载模型")).accessibilityLabel(l("Downloading a model", "正在下载模型"))
            } else if page == .general && updater.state.hasPendingUpdate {
                Circle().fill(Color.patter).frame(width: 7, height: 7)
                    .accessibilityLabel(l("Update available", "有可用更新"))
            } else if page == .shortcuts && !shortcuts.found.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    .help(l("Some shortcuts are already in use", "部分快捷键已被占用"))
                    .accessibilityLabel(l("Some shortcuts are already in use", "部分快捷键已被占用"))
            }
        }.tag(page)
    }

    private func activity(_ page: AppState.Page) -> Bool {
        switch page {
        case .sources: state.running
        case .screen: reader.busy
        case .documents: document.busy
        default: false
        }
    }
}

/// A floating notice under the toolbar; the content keeps its full height.
private struct IssueBanner: View {
    let message: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(message).font(.callout).textSelection(.enabled).lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: dismiss) { Image(systemName: "xmark").font(.callout.weight(.semibold)) }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help(l("Dismiss message", "关闭提示")).accessibilityLabel(l("Dismiss message", "关闭提示"))
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: 560)
        .glassSurface(in: RoundedRectangle(cornerRadius: 16, style: .continuous), tint: .orange)
        .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
    }
}
