import ServiceManagement
import SwiftUI

/// Opening at login, then the installed version and how it updates.
struct GeneralSettingsView: View {
    let updater: AppUpdater
    @State private var login = SMAppService.mainApp.status
    @State private var issue: String?

    var body: some View {
        Form {
            Section(l("Startup", "启动")) {
                Toggle(isOn: Binding(get: { login == .enabled || login == .requiresApproval }, set: setLogin)) {
                    SettingsLabel(title: l("Open at login", "登录时打开"),
                                  detail: l("Keeps shortcuts and automatic captions available after a restart.", "重启后仍可使用快捷键和自动字幕。"))
                }
                if login == .requiresApproval {
                    LabeledContent {
                        Button(l("Open Login Items…", "打开登录项…")) { SMAppService.openSystemSettingsLoginItems() }
                    } label: {
                        SettingsLabel(title: l("Waiting for your approval", "等待你的批准"),
                                      detail: l("Turn on Patter in System Settings.", "请在系统设置中启用 Patter。"), icon: "exclamationmark.triangle")
                    }
                }
                if let issue { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled) }
            }
            UpdateSections(updater: updater)
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login = SMAppService.mainApp.status }
    }

    private func setLogin(_ on: Bool) {
        issue = nil
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { issue = error.localizedDescription }
        login = SMAppService.mainApp.status
    }
}
