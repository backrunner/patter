import AppKit
import SwiftUI

/// System permissions, what Patter keeps on disk, and which apps it never hears.
struct PrivacySettingsView: View {
    @ObservedObject var state: AppState
    @AppStorage("saveTranscripts") private var archive = false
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
            SystemPermissionsSection()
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
        .labeledContentStyle(CenteredSettingsRowStyle())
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
        .onAppear { state.refresh() }
    }
}

struct SystemPermissionsSection: View {
    var screenRecording: SystemPrivacy = .screenRecording
    var accessibility: SystemPrivacy = .accessibility
    @State private var screenAllowed = false
    @State private var accessibilityAllowed = false

    var body: some View {
        Section {
            row(screenRecording, allowed: screenAllowed, title: l("Screen Recording", "屏幕录制"),
                detail: l("For region and full-screen translation. Restart Patter if macOS asks.",
                          "用于框选和全屏翻译。如果系统提示，请重新打开 Patter。"),
                icon: "rectangle.dashed.badge.record")

            // Core Audio requests its own permission on first use. The screen
            // preflight cannot tell us whether audio-only capture is allowed.
            LabeledContent {
                Button(l("Manage…", "管理…")) { screenRecording.openSettings() }
                    .accessibilityLabel(l("Manage system audio recording", "管理系统录音权限"))
            } label: {
                SettingsLabel(title: l("System Audio Recording Only", "仅系统录音"),
                              detail: l("Patter asks when you first caption an app. Captions work without screen recording.",
                                        "首次收听应用声音时申请。生成实时字幕无需录屏。"),
                              icon: "speaker.wave.2")
            }

            row(accessibility, allowed: accessibilityAllowed, title: l("Read and Replace Selected Text", "读取和替换选中文字"),
                detail: accessibilityAllowed
                    ? l("Manage access in \(SystemPrivacy.accessibilityPane). Text is replaced only when you ask.",
                        "在「\(SystemPrivacy.accessibilityPane)」中管理权限。仅在你要求时替换文字。")
                    : SystemPrivacy.selectionInstructions,
                icon: "accessibility", allowedText: selectionStatus)
        } header: {
            Text(l("Permissions", "系统权限"))
        } footer: {
            if !screenAllowed || !accessibilityAllowed {
                HStack {
                    SettingsFooter(l("If \(SystemPrivacy.appName) isn't listed, click + in System Settings to add it.",
                                     "如果列表中没有 \(SystemPrivacy.appName)，请在系统设置中点「＋」添加。"))
                    Button(l("Show in Finder", "在访达中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                    }
                    .fixedSize()
                }
            }
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private var selectionStatus: String {
        // A positive AX check may apply to just one app on macOS 27.3.
        if #available(macOS 27.3, *) { return l("Configured", "已配置") }
        return l("Allowed", "已允许")
    }

    private func refresh() {
        screenAllowed = screenRecording.isAllowed()
        accessibilityAllowed = accessibility.isAllowed()
    }

    private func row(_ permission: SystemPrivacy, allowed: Bool, title: String, detail: String,
                     icon: String, allowedText: String = l("Allowed", "已允许")) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                StatusBadge(text: allowed ? allowedText : l("Not allowed", "未允许"), tint: allowed ? .green : .orange)
                Button(allowed ? l("Manage…", "管理…") : l("Allow…", "允许…")) {
                    permission.manage()
                    refresh()
                }
                .accessibilityLabel(allowed ? l("Manage \(title)", "管理\(title)权限") : l("Allow \(title)", "允许\(title)"))
            }
            .fixedSize()
        } label: {
            SettingsLabel(title: title, detail: detail, icon: icon)
        }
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
