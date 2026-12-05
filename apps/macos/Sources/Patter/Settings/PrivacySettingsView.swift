import AppKit
import ApplicationServices
import CoreGraphics
import SwiftUI

/// System permissions, what Patter keeps on disk, and which apps it never hears.
struct PrivacySettingsView: View {
    @ObservedObject var state: AppState
    @AppStorage("saveTranscripts") private var archive = false
    @State private var screenAllowed = CGPreflightScreenCaptureAccess()
    @State private var accessibilityAllowed = AXIsProcessTrusted()

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        if screenAllowed { StatusBadge(text: l("Allowed", "已允许")) }
                        Button(l("Open…", "打开…")) { SystemPrivacy.openScreenRecording() }
                    }
                } label: {
                    SettingsLabel(title: l("Screen & System Audio Recording", "屏幕与系统录音"),
                                  detail: l("Used to hear apps and to read text on screen. macOS asks the first time.",
                                            "用于收听应用声音和识别屏幕文字。首次使用时由 macOS 询问。"),
                                  icon: "rectangle.dashed.badge.record")
                }
                LabeledContent {
                    HStack(spacing: 8) {
                        StatusBadge(text: accessibilityAllowed ? l("Allowed", "已允许") : l("Not allowed", "未允许"),
                                    tint: accessibilityAllowed ? .green : .orange)
                        Button(l("Open…", "打开…")) { SystemPrivacy.openAccessibility() }
                    }
                } label: {
                    SettingsLabel(title: l("Accessibility", "辅助功能"),
                                  detail: l("Used only to read the text you select for translation.", "仅用于读取你选中并要翻译的文字。"),
                                  icon: "accessibility")
                }
            } header: { Text(l("System access", "系统权限")) }
            Section {
                Toggle(isOn: $archive) {
                    SettingsLabel(title: l("Save new captions on this Mac", "在本机保存新定稿"),
                                  detail: l("Finished lines are kept so you can reopen and export them later.", "定稿会保存在本机，之后可重新打开和导出。"))
                }
                LabeledContent(l("Saved sessions", "已保存的会话")) {
                    Button(l("Show Transcript", "查看转写记录")) { state.page = .transcript }
                }
            } header: { Text(l("Transcript history", "转写历史")) }
              footer: { SettingsFooter(l("Audio stays in memory.", "原始音频仅在内存中处理。")) }
            Section {
                if state.blocked.isEmpty {
                    Text(l("No excluded apps", "暂无排除的应用")).foregroundStyle(.secondary)
                }
                ForEach(state.blocked.sorted(), id: \.self) { identity in
                    ExcludedSourceRow(identity: identity) { state.allow(identity) }
                }
                Menu(l("Exclude a Source…", "排除来源…")) {
                    Button(l("Choose Applications…", "选择应用…")) { state.chooseExcludedApplications() }
                    if !state.sources.isEmpty { Divider() }
                    ForEach(state.sources) { source in
                        Button("\(source.name) · PID \(source.pid)") { state.exclude(source) }.disabled(state.isBlocked(source))
                    }
                }.fixedSize()
            } header: { Text(l("Excluded sources", "已排除的来源")) }
              footer: { SettingsFooter(l("Patter never captures these apps, including when following system audio.",
                               "Patter 不会采集这些应用，包括跟随系统声音时。")) }
        }
        .formStyle(.grouped)
        .onAppear { state.refresh(); refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshPermissions() }
    }

    private func refreshPermissions() {
        screenAllowed = CGPreflightScreenCaptureAccess()
        accessibilityAllowed = AXIsProcessTrusted()
    }
}

/// Shows an exclusion by its app name and icon when the identifier is an installed bundle.
private struct ExcludedSourceRow: View {
    let identity: String
    let allow: () -> Void

    var body: some View {
        let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identity)
        LabeledContent {
            Button(l("Allow", "重新允许"), action: allow)
                .accessibilityLabel(l("Allow ", "重新允许 ") + name(app))
        } label: {
            HStack(spacing: 10) {
                if let app {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: app.path)).resizable().frame(width: 22, height: 22)
                } else {
                    Image(systemName: "app.dashed").font(.system(size: 17)).foregroundStyle(.secondary).frame(width: 22)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(name(app))
                    if app != nil { Text(verbatim: identity).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }

    private func name(_ app: URL?) -> String {
        guard let app else { return identity }
        return FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }
}
