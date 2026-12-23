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

    /// Outside services that receive text or audio, by host.
    private var outside: [String] {
        let config = state.remoteConfiguration
        let used = Set(([config.stages] + config.overrides.values).flatMap { [$0.asr, $0.mt] }.compactMap { $0 })
        return Set(config.devices.filter { used.contains($0.id) && $0.exposure == .thirdParty }.compactMap { $0.baseURL.host }).sorted()
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Button(l("Connections…", "查看连接…")) { state.page = .connections }
                } label: {
                    if outside.isEmpty {
                        SettingsLabel(title: l("No outside service receives your data", "没有外部服务接收你的数据"),
                                      detail: l("Text and audio stay on this Mac and devices you added.", "文字和音频只在此 Mac 及你添加的设备上处理。"),
                                      icon: "lock.laptopcomputer")
                    } else {
                        SettingsLabel(title: l("Some data goes to ", "部分数据会发送至 ") + ListFormatter.localizedString(byJoining: outside),
                                      detail: l("Its privacy policy applies to what it receives.", "其收到的内容适用该服务的隐私政策。"),
                                      icon: "arrow.up.forward.circle")
                    }
                }
            } header: { Text(l("Where your data goes", "数据去向")) }
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        StatusBadge(text: screenAllowed ? l("Allowed", "已允许") : l("Not allowed", "未允许"), tint: screenAllowed ? .green : .orange)
                        Button(l("Open…", "打开…")) { SystemPrivacy.openScreenRecording() }
                    }
                } label: {
                    SettingsLabel(title: l("Screen & System Audio Recording", "屏幕与系统录音"),
                                  detail: l("To hear apps and read text on screen.",
                                            "用于收听应用声音和识别屏幕文字。"),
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
                                  detail: l("To read the text you select, and replace it when you ask.", "用于读取你选中的文字，并在你要求时替换。"),
                                  icon: "accessibility")
                }
            } header: { Text(l("Permissions", "系统权限")) }
            Section {
                Toggle(isOn: $archive) {
                    SettingsLabel(title: l("Save transcripts on this Mac", "在此 Mac 上保存转写记录"),
                                  detail: l("Reopen and export them later. Audio is never saved.", "之后可重新打开和导出。音频不会保存。"))
                }
                LabeledContent(l("Saved sessions", "已保存的会话")) {
                    Button(l("Show Transcript", "查看转写记录")) { state.page = .transcript }
                }
            } header: { Text(l("Transcripts", "转写记录")) }
            Section {
                if state.blocked.isEmpty {
                    Text(l("None", "无")).foregroundStyle(.secondary)
                }
                ForEach(state.blocked.sorted(), id: \.self) { identity in
                    ExcludedSourceRow(identity: identity) { state.allow(identity) }
                }
                ProcessRuleMenu(
                    title: l("Add an App…", "添加应用…"),
                    state: state,
                    existing: state.blocked,
                    chooseApplications: { state.chooseExcludedApplications() },
                    onSelectIdentity: { state.exclude($0) },
                    onSelectSource: { state.exclude($0) },
                    onManualEntry: { showManualExclude = true }
                )
            } header: { Text(l("Apps Patter never hears", "从不收听的应用")) }
              footer: { SettingsFooter(l("Applies everywhere, including automatic captions and System audio.", "在所有模式下生效，包括自动字幕和系统声音。")) }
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
