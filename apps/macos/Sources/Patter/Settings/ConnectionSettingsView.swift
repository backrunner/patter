import AppKit
import SwiftUI

/// Other devices that run inference for this Mac, this Mac serving others, and Chrome.
struct ConnectionSettingsView: View {
    @ObservedObject var state: AppState
    var body: some View {
        Form {
            InferenceDevicesSection(state: state)
            InferenceHostSection(host: state.inferenceHost, library: state.library)
            ChromeExtensionSection()
        }
        .formStyle(.grouped)
    }
}

// MARK: - Using other devices

private struct InferenceDevicesSection: View {
    @ObservedObject var state: AppState
    @State private var adding = false
    @State private var scope = ""
    @State private var error: String?
    private var config: RemoteConfiguration { state.remoteConfiguration }
    private var locations: StageLocations { config.overrides[scope] ?? config.stages }

    var body: some View {
        Section {
            if config.devices.isEmpty {
                SettingsLabel(title: l("Everything runs on this Mac", "全部在此 Mac 上运行"),
                              detail: l("Connect another Mac running Patter, or a compatible API endpoint, to transcribe or translate there instead.",
                                        "可以连接另一台运行 Patter 的 Mac 或兼容的 API 端点，在那里听写或翻译。"),
                              icon: "laptopcomputer")
            }
            ForEach(config.devices) { device in
                LabeledContent {
                    HStack(spacing: 8) {
                        if device.exposure == .thirdParty { StatusBadge(text: l("Leaves this Mac", "数据离开本机"), tint: .orange) }
                        Button(l("Forget", "移除")) { forget(device) }.disabled(state.running)
                    }
                } label: {
                    SettingsLabel(title: device.name, detail: capabilities(device),
                                  icon: device.pin != nil ? "desktopcomputer" : device.exposure == .thirdParty ? "cloud" : "server.rack")
                }
            }
            HStack {
                Button(l("Connect a Device…", "连接设备…")) { adding = true }
                Spacer()
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
        } header: { Text(l("Inference devices", "推理设备")) }
        .sheet(isPresented: $adding) {
            RemoteConnectionSheet { profile, translates in
                change { $0.devices.append(profile); if translates { $0.stages.mt = profile.id } }
            }
        }

        if !config.devices.isEmpty {
            Section {
                Picker(l("Apply to", "应用于"), selection: $scope) {
                    Text(l("All sources", "所有来源")).tag("")
                    let known = Set(state.sources.map(state.identity)).union(config.overrides.keys)
                    if !known.isEmpty { Divider() }
                    ForEach(known.sorted(), id: \.self) { key in
                        Text(state.sources.first(where: { state.identity($0) == key })?.name ?? key).tag(key)
                    }
                }
                placement(l("Transcribe audio", "听写音频"), key: \.asr)
                placement(l("Translate text", "翻译文本"), key: \.mt)
                if !scope.isEmpty, config.overrides[scope] != nil {
                    HStack {
                        StatusBadge(text: l("Custom", "已自定义"), tint: .accentColor)
                        Spacer()
                        Button(l("Use Defaults for This Source", "此来源使用默认设置")) {
                            change { $0.overrides.removeValue(forKey: scope) }
                        }
                    }
                }
                if let text = outside(\.mt) {
                    Label(l("Selections, typed text, web pages, screen text and caption text are sent to \(text). Its privacy policy applies, and it may charge for tokens.",
                            "选中、输入、网页、屏幕及字幕中的文字会发送至 \(text)，适用其隐私政策，并可能按用量收费。"), systemImage: "arrow.up.forward.circle")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if let audio = outside(\.asr) {
                    Label(l("Recorded audio is sent to \(audio).", "采集的音频会发送至 \(audio)。"), systemImage: "arrow.up.forward.circle")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            } header: { Text(l("Where to run", "运行位置")) }
              footer: {
                if state.running { RunningNotice() }
                else { SettingsFooter(l("Choose a source to run it somewhere other than the default.", "选择某个来源，可让它在默认位置之外运行。")) }
            }
            .disabled(state.running)
        }
    }

    private func capabilities(_ device: RemoteProfile) -> String {
        let roles = [device.asrModel.isEmpty ? nil : l("Transcription", "听写"),
                     device.mtModel.isEmpty ? nil : l("Translation", "翻译")].compactMap { $0 }
        return (roles + [device.baseURL.host ?? ""]).filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The outside service this stage uses, if any.
    private func outside(_ key: KeyPath<StageLocations, UUID?>) -> String? {
        config.devices.first { $0.id == locations[keyPath: key] && $0.exposure == .thirdParty }.flatMap { $0.baseURL.host }
    }

    private func placement(_ title: String, key: WritableKeyPath<StageLocations, UUID?>) -> some View {
        Picker(title, selection: Binding(get: { locations[keyPath: key] }, set: { value in
            var locations = self.locations; locations[keyPath: key] = value
            change { if scope.isEmpty { $0.stages = locations } else { $0.overrides[scope] = locations } }
        })) {
            Text(l("This Mac", "此 Mac")).tag(UUID?.none)
            ForEach(config.devices.filter { key == \.asr ? !$0.asrModel.isEmpty : !$0.mtModel.isEmpty }) { device in
                Text(device.name).tag(Optional(device.id))
            }
        }
    }

    private func forget(_ device: RemoteProfile) {
        do {
            try RemoteCredentials.set("", id: device.id)
            RemoteEndpoint.forget(device.id)
            change { c in
                c.devices.removeAll { $0.id == device.id }
                func clear(_ loc: inout StageLocations) {
                    if loc.asr == device.id { loc.asr = nil }; if loc.mt == device.id { loc.mt = nil }
                }
                clear(&c.stages)
                for key in Array(c.overrides.keys) { clear(&c.overrides[key]!) }
            }
        } catch { self.error = error.localizedDescription }
    }

    private func change(_ modify: (inout RemoteConfiguration) -> Void) {
        var next = config; modify(&next)
        do { try state.applyRemoteConfiguration(next); error = nil }
        catch { self.error = error.localizedDescription }
    }
}

// MARK: - Serving other devices

private struct InferenceHostSection: View {
    @ObservedObject var host: InferenceHostController
    @ObservedObject var library: ModelLibrary
    @State private var audio = true
    @State private var text = true

    private var hasModels: Bool { !library.ready.isDisjoint(with: ["asr", "mt"]) }
    private var canInvite: Bool { (audio && library.ready.contains("asr")) || (text && library.ready.contains("mt")) }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { host.running }, set: { value in
                if value { host.start(asr: ModelLibrary.selectedURL(for: "asr"), mt: ModelLibrary.selectedURL(for: "mt")) }
                else { host.stop() }
            })) {
                SettingsLabel(title: l("Inference host", "推理主机"),
                              detail: hasModels || host.running
                                ? l("Let Macs you pair use this Mac's models over the local network.", "允许已配对的 Mac 通过局域网使用此 Mac 的模型。")
                                : l("Download a transcription or translation model first.", "请先下载听写或翻译模型。"),
                              icon: "antenna.radiowaves.left.and.right")
            }.disabled(!host.running && !hasModels)
            if host.running, !host.address.isEmpty {
                LabeledContent(l("Address", "地址")) {
                    HStack(spacing: 8) {
                        Text(host.address).font(.callout.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                        CopyButton(value: host.address).labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                LabeledContent(l("New devices may", "新设备可以")) {
                    HStack(spacing: 14) {
                        Toggle(l("Transcribe", "听写"), isOn: $audio).disabled(!library.ready.contains("asr"))
                        Toggle(l("Translate", "翻译"), isOn: $text).disabled(!library.ready.contains("mt"))
                    }.toggleStyle(.checkbox)
                }
                LabeledContent {
                    if let invitation = host.invitation {
                        HStack(spacing: 6) {
                            CopyButton(title: l("Copy Pairing Link", "复制配对链接"), value: invitation)
                            Button { host.createInvitation(audio: audio && library.ready.contains("asr"), text: text && library.ready.contains("mt")) }
                                label: { Image(systemName: "arrow.clockwise") }
                                .disabled(!canInvite)
                                .help(l("Create a new link with the current permissions", "按当前权限重新生成链接"))
                                .accessibilityLabel(l("Create a new pairing link", "重新生成配对链接"))
                        }
                    } else {
                        Button(l("Create Pairing Link", "生成配对链接")) {
                            host.createInvitation(audio: audio && library.ready.contains("asr"), text: text && library.ready.contains("mt"))
                        }.disabled(!canInvite)
                    }
                } label: {
                    SettingsLabel(title: l("Pairing link", "配对链接"),
                                  detail: host.invitation == nil
                                    ? l("Paste it into Connect a Device on the other Mac.", "在另一台 Mac 的「连接设备」中粘贴。")
                                    : l("Single use · expires in 5 minutes", "单次使用 · 5 分钟内有效"))
                }
                ForEach(host.devices) { device in
                    LabeledContent {
                        Button(l("Revoke", "撤销授权")) { host.revoke(device.id) }
                    } label: {
                        let active = [device.audioRequests.flatMap { $0 > 0 ? l("Transcribing", "正在听写") : nil },
                                      device.textRequests.flatMap { $0 > 0 ? l("Translating", "正在翻译") : nil }].compactMap { $0 }
                        SettingsLabel(title: device.name, detail: ([device.permissions] + active).joined(separator: " · "),
                                      icon: "desktopcomputer")
                    }
                }
            }
            if let error = host.error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
        } header: { Text(l("Share this Mac", "共享此 Mac 的模型")) }
    }
}

// MARK: - Chrome

private struct ChromeExtensionSection: View {
    @State private var enabled = BrowserIntegration.enabled
    @State private var issue: String?
    @State private var connected = false

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { enabled }, set: { value in
                do {
                    if value { try BrowserIntegration.enable() } else { try BrowserIntegration.disable() }
                    issue = nil
                } catch { issue = error.localizedDescription }
                enabled = BrowserIntegration.enabled
            })) {
                SettingsLabel(title: l("Connect Chrome extension", "连接 Chrome 扩展"),
                              detail: l("Translate pages and selections, and caption tab audio, with the model Patter already uses.", "用 Patter 已加载的模型翻译网页和选中文字，并为标签页音频生成字幕。"),
                              icon: "puzzlepiece.extension")
            }
            if enabled {
                if connected {
                    LabeledContent {
                        Button(l("Stop Session", "停止会话")) { BrowserIntegration.stopSessions() }
                    } label: {
                        HStack(spacing: 8) {
                            Text(l("Browser session", "浏览器会话"))
                            StatusBadge(text: l("Active", "进行中"))
                        }
                    }
                }
                LabeledContent {
                    Button(l("Show in Finder", "在访达中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([BrowserIntegration.extensionFolder])
                    }
                } label: {
                    SettingsLabel(title: l("Unpacked extension", "已解压的扩展程序"),
                                  detail: l("In chrome://extensions, turn on Developer mode, choose Load unpacked, then select this folder.",
                                            "在 chrome://extensions 开启开发者模式，点击「加载已解压的扩展程序」，选择此文件夹。"))
                }
            }
            if let issue { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).textSelection(.enabled) }
        } header: { Text(verbatim: "Google Chrome") }
        .onAppear { enabled = BrowserIntegration.enabled; connected = BrowserCaptureLease.hasOpenSessions }
        .onReceive(DistributedNotificationCenter.default().publisher(for: BrowserIntegration.activityNotification)) { _ in
            connected = BrowserCaptureLease.hasOpenSessions
        }
    }
}
