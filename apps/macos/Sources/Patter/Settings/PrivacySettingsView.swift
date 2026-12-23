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
    @State private var showManualExclude = false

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
                                  detail: l("Used to read the text you select, and to replace it when you ask.", "用于读取你选中的文字，并在你要求时替换为译文。"),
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
                    Text(l("No excluded apps or processes", "暂无排除的应用或进程")).foregroundStyle(.secondary)
                }
                ForEach(state.blocked.sorted(), id: \.self) { identity in
                    ExcludedSourceRow(identity: identity) { state.allow(identity) }
                }
                ProcessRuleMenu(
                    title: l("Exclude a Process or App…", "排除进程或应用…"),
                    state: state,
                    existing: state.blocked,
                    chooseApplications: { state.chooseExcludedApplications() },
                    onSelectIdentity: { state.exclude($0) },
                    onSelectSource: { state.exclude($0) },
                    onManualEntry: { showManualExclude = true }
                )
            } header: { Text(l("Excluded processes & apps", "已排除的进程与应用")) }
              footer: { SettingsFooter(l("Patter never captures these apps or processes in any mode, including Automatic Captions and System Audio.",
                               "Patter 在任何模式下都不会采集这些应用或进程，包括自动字幕与系统声音。")) }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showManualExclude) {
            ManualRuleSheet(
                title: l("Exclude Process or App", "排除进程或应用"),
                message: l("Enter an app Bundle ID or process executable name. Patter will never capture audio from it in any mode.",
                           "输入应用的 Bundle ID 或进程可执行文件名。Patter 在任何模式下都不会采集其声音。"),
                confirmTitle: l("Exclude", "排除")
            ) { input in
                state.excludeRule(rawInput: input)
            }
        }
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
        let label = ApplicationLabel(identity: identity)
        LabeledContent {
            Button(l("Allow", "重新允许"), action: allow)
                .accessibilityLabel(l("Allow ", "重新允许 ") + label.name)
        } label: { label }
    }
}
