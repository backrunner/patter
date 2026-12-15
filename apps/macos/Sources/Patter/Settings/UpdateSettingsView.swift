import AppKit
import SwiftUI

/// Software updates: stable/beta channels, automatic background checking, and verified DMG installation.
struct UpdateSettingsView: View {
    @ObservedObject var updater: AppUpdater

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 44, height: 44)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Text(verbatim: "Patter").font(.headline)
                            Text(verbatim: "v\(updater.currentVersion)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(verbatim: "(\(updater.currentBuild))")
                                .font(.caption.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                        Text(l("Apple Silicon · macOS 14.2+", "Apple Silicon · macOS 14.2+"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    statusBadge
                }
                .padding(.vertical, 2)

                LabeledContent {
                    actionButton
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Image(systemName: statusSymbol)
                                .foregroundStyle(statusColor)
                                .accessibilityHidden(true)
                            Text(statusMessage)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if case .downloading(_, let progress) = updater.state {
                            if let progress {
                                ProgressView(value: progress)
                                    .progressViewStyle(.linear)
                                    .frame(maxWidth: 260)
                            } else {
                                ProgressView()
                                    .progressViewStyle(.linear)
                                    .frame(maxWidth: 260)
                            }
                        }
                        HStack(spacing: 12) {
                            if let checked = updater.lastCheckedAt {
                                Text(l("Last checked ", "上次检查 ") + checked.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let url = updater.releaseURL {
                                Link(l("Release Notes", "查看更新说明"), destination: url)
                                    .font(.caption)
                            }
                        }
                    }
                }
            } header: {
                Text(l("Software Update", "软件更新"))
            } footer: {
                if !updater.isSupported {
                    SettingsFooter(unsupportedReason)
                }
            }

            Section {
                Picker(selection: Binding(get: { updater.channel }, set: { updater.setChannel($0) })) {
                    ForEach(AppUpdateChannel.allCases) { channel in
                        Text(channel.title).tag(channel)
                    }
                } label: {
                    SettingsLabel(
                        title: l("Update channel", "更新通道"),
                        detail: updater.channel == .stable
                            ? l("Receive stable releases only. Switching channels never downgrades.",
                                "只接收正式版，切换通道不会降级。")
                            : l("Receive beta builds as well as newer stable releases.",
                                "提前体验 Beta 新功能，也接收后续正式版。"),
                        icon: "arrow.triangle.branch"
                    )
                }
                .pickerStyle(.segmented)
                .disabled(updater.state == .installing)

                Toggle(isOn: Binding(get: { updater.automaticallyChecks }, set: { updater.setAutomaticallyChecks($0) })) {
                    SettingsLabel(
                        title: l("Check for updates automatically", "自动检查更新"),
                        detail: l("Check GitHub Releases daily in the background.", "每天在后台检查 GitHub Releases。"),
                        icon: "clock.arrow.2.circlepath"
                    )
                }

                Toggle(isOn: Binding(get: { updater.automaticallyDownloads }, set: { updater.setAutomaticallyDownloads($0) })) {
                    SettingsLabel(
                        title: l("Download updates automatically", "自动下载更新"),
                        detail: l("Verify signatures and notarization in the background. You decide when to restart.",
                                  "在后台下载并验证签名与公证，由你决定何时重启安装。"),
                        icon: "arrow.down.circle"
                    )
                }
                .disabled(!updater.automaticallyChecks)
            } header: {
                Text(l("Preferences", "更新设置"))
            } footer: {
                SettingsFooter(l(
                    "Updates are downloaded directly from GitHub Releases and verified against Apple Developer ID signing and notarization before installation. Your models, transcripts, and settings stay intact.",
                    "更新直接从 GitHub Releases 下载，安装前会校验 SHA-256、Apple Developer ID 签名与公证票据。已下载的模型、转写记录和设置都会保留。"
                ))
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var statusBadge: some View {
        switch updater.state {
        case .current:
            StatusBadge(text: l("Up to date", "已是最新"), tint: .green)
        case .available(let version):
            StatusBadge(text: l("Update \(version)", "新版本 \(version)"), tint: .accentColor)
        case .ready(let version):
            StatusBadge(text: l("Ready · \(version)", "已就绪 · \(version)"), tint: .accentColor)
        case .failed:
            StatusBadge(text: l("Attention", "需要处理"), tint: .orange)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var actionButton: some View {
        switch updater.state {
        case .available:
            Button(l("Download Update", "下载更新")) { updater.download() }
                .glassButtonStyle(prominent: true)
        case .ready:
            Button(l("Restart and Update", "重启并更新")) { Task { await updater.install() } }
                .glassButtonStyle(prominent: true)
        case .checking, .downloading, .installing:
            ProgressView().controlSize(.small)
        default:
            Button(l("Check Now", "检查更新")) { updater.check(manual: true) }
                .disabled(!updater.canCheck)
        }
    }

    private var statusMessage: String {
        switch updater.state {
        case .idle:
            return updater.isSupported
                ? l("Checks for updates daily in the background.", "每天自动检查更新。")
                : l("Automatic updates are inactive for this build.", "当前构建未启用自动更新。")
        case .checking:
            return l("Checking for updates…", "正在检查更新…")
        case .current:
            return l("Patter is up to date.", "当前已是最新版本。")
        case .available(let version):
            return l("Version \(version) is available.", "发现新版本 \(version)。")
        case .downloading(let version, let progress):
            if let progress {
                return l("Downloading \(version) (\(Int((progress * 100).rounded()))%)…",
                         "正在下载 \(version)（\(Int((progress * 100).rounded()))%）…")
            }
            return l("Verifying \(version)…", "正在验证 \(version)…")
        case .ready(let version):
            return l("Version \(version) is verified and ready to install.", "\(version) 已验证并准备好安装。")
        case .installing:
            return l("Installing update and restarting…", "正在安装更新并重启…")
        case .failed(let reason):
            return reason
        }
    }

    private var statusSymbol: String {
        switch updater.state {
        case .current: return "checkmark.circle.fill"
        case .available, .ready: return "arrow.down.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        default: return "arrow.triangle.2.circlepath"
        }
    }

    private var statusColor: Color {
        switch updater.state {
        case .current: return .green
        case .available, .ready: return .accentColor
        case .failed: return .orange
        default: return .secondary
        }
    }

    private var unsupportedReason: String {
        if !updater.isInstalledInApplications {
            return l("Move Patter.app to /Applications or ~/Applications to enable in-app updates.",
                     "将 Patter.app 安装到 /Applications 或 ~/Applications 后即可启用应用内自动更新。")
        }
        return l("This build is not signed with a Developer ID certificate. Official signed releases from GitHub support automatic updates.",
                 "当前构建未使用 Developer ID 证书签名。从 GitHub 下载的正式签名版本支持自动更新。")
    }
}
