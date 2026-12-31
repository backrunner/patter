import AppKit
import SwiftUI

/// Services and Macs that do the work, Chrome, and this Mac serving others.
struct ConnectionSettingsView: View {
    @ObservedObject var state: AppState
    var body: some View {
        Form {
            InferenceDevicesSection(state: state)
            ChromeExtensionSection()
            InferenceHostSection(host: state.inferenceHost, library: state.library)
        }
        .formStyle(.grouped)
    }
}

// MARK: - Using other devices

private struct InferenceDevicesSection: View {
    @ObservedObject var state: AppState
    @State private var adding = false
    @State private var forgetting: RemoteProfile?
    @State private var scope = ""
    @State private var error: String?
    private var config: RemoteConfiguration { state.remoteConfiguration }
    private var locations: StageLocations { config.overrides[scope] ?? config.stages }

    var body: some View {
        Section {
            if config.devices.isEmpty {
                SettingsLabel(title: l("Everything runs on this Mac", "全部在此 Mac 上运行"),
                              detail: l("Add an API service such as OpenAI or Gemini, or another Mac running Patter, to use it instead.",
                                        "也可以添加 OpenAI、Gemini 等 API 服务，或另一台运行 Patter 的 Mac。"),
                              icon: "laptopcomputer")
            }
            ForEach(config.devices) { device in
                LabeledContent {
                    HStack(spacing: 8) {
                        if device.exposure == .thirdParty { StatusBadge(text: l("Leaves this Mac", "数据离开本机"), tint: .orange) }
                        Button(l("Remove…", "移除…")) { forgetting = device }.disabled(state.running)
                    }
                } label: {
                    SettingsLabel(title: device.name, detail: capabilities(device),
                                  icon: device.pin != nil ? "desktopcomputer" : device.exposure == .thirdParty ? "cloud" : "server.rack")
                }
            }
            HStack {
                Spacer()
                Button(l("Add Service or Mac…", "添加服务或 Mac…")) { adding = true }
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
        } header: { Text(l("Services and other Macs", "服务与其他 Mac")) }
        .sheet(isPresented: $adding) {
            OnlineModelSheet(start: .choose, kind: nil, running: state.running) { profile, kind in
                var next = config
                next.devices.append(profile)
                if !state.running, !profile.model(for: kind).isEmpty { next.use(profile.id, for: kind) }
                try state.applyRemoteConfiguration(next)
            }
        }
        .confirmationDialog(l("Remove “\(forgetting?.name ?? "")”?", "移除“\(forgetting?.name ?? "")”？"),
                            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { device in
            Button(l("Remove", "移除"), role: .destructive) { forget(device) }
        } message: { _ in
            Text(l("Its saved key is deleted, and work it did moves back to this Mac.", "已保存的密钥会被删除，相关任务改回在此 Mac 上运行。"))
        }

        if !config.devices.isEmpty {
            Section {
                LabeledContent {
                    Button(l("Models…", "模型…")) { state.page = .models }
                } label: {
                    SettingsLabel(title: l("Used for everything", "默认使用"), detail: summary, icon: "square.stack.3d.up")
                }
                Picker(l("Choose differently for", "单独设置"), selection: $scope) {
                    Text(l("No app", "无")).tag("")
                    let known = Set(state.sources.map(state.identity)).union(config.overrides.keys)
                    if !known.isEmpty { Divider() }
                    ForEach(known.sorted(), id: \.self) { key in
                        Text(state.sources.first(where: { state.identity($0) == key })?.name ?? key).tag(key)
                    }
                }
                if !scope.isEmpty {
                    placement(l("Transcribe speech with", "听写使用"), key: \.asr)
                    placement(l("Translate with", "翻译使用"), key: \.mt)
                    if config.overrides[scope] != nil {
                        HStack {
                            StatusBadge(text: l("Custom", "已自定义"), tint: .patterText)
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
                }
            } header: { Text(l("What each one does", "分工")) }
              footer: {
                if state.running { RunningNotice() }
                else { SettingsFooter(l("For example, caption one app with an online service and everything else on this Mac.", "例如，某个应用使用在线服务生成字幕，其余仍在此 Mac 上处理。")) }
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

    /// “Translation: OpenAI · Transcription: this Mac”
    private var summary: String {
        [("mt", ModelText.title("mt")), ("asr", ModelText.title("asr"))].map { kind, title in
            title + l(": ", "：") + (config.device(for: kind)?.name ?? l("this Mac", "此 Mac"))
        }.joined(separator: " · ")
    }

    private func forget(_ device: RemoteProfile) {
        do { try state.forgetDevice(device.id) } catch { self.error = error.localizedDescription }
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
    @State private var showingCode = false

    private var hasModels: Bool { !library.ready.isDisjoint(with: ["asr", "mt"]) }
    private var canInvite: Bool { (audio && library.ready.contains("asr")) || (text && library.ready.contains("mt")) }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { host.running }, set: { value in
                if value { host.start(asr: ModelLibrary.selectedURL(for: "asr"), mt: ModelLibrary.selectedURL(for: "mt")) }
                else { host.stop() }
            })) {
                SettingsLabel(title: l("Share models with my devices", "与我的其他设备共享模型"),
                              detail: hasModels || host.running
                                ? l("Pair a Mac, iPhone or iPad on your local network.", "可配对局域网内的 Mac、iPhone 和 iPad。")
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
                            Button { showingCode = true } label: { Image(systemName: "qrcode") }
                                .help(l("Show pairing code", "显示配对二维码"))
                                .accessibilityLabel(l("Show pairing code", "显示配对二维码"))
                                .popover(isPresented: $showingCode) {
                                    VStack(spacing: 12) {
                                        if let code = TransferCode.image(for: invitation) {
                                            Image(decorative: code, scale: 1).resizable().interpolation(.none)
                                                .frame(width: 220, height: 220)
                                                .padding(20).background(.white, in: RoundedRectangle(cornerRadius: 16))
                                                .privacySensitive()
                                            Text(l("On iPhone or iPad, open Patter → Settings → Pair a Mac.",
                                                   "在 iPhone 或 iPad 上打开 Patter → 设置 → 配对 Mac。"))
                                            if let fingerprint = TransferCode.fingerprint(in: invitation) {
                                                VStack(spacing: 4) {
                                                    Text(l("Fingerprint", "指纹")).font(.caption)
                                                    Text(fingerprint).font(.caption.monospaced())
                                                        .fixedSize(horizontal: false, vertical: true)
                                                        .textSelection(.enabled)
                                                }.foregroundStyle(.secondary)
                                            }
                                        } else { Text(l("Copy the pairing link instead.", "请复制配对链接。")) }
                                    }.frame(width: 260).multilineTextAlignment(.center).padding(18)
                                }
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
                                    ? l("Scan the code on iPhone or iPad, or copy the link.", "用 iPhone 或 iPad 扫码，或复制链接配对。")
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
        } header: { Text(l("Sharing", "共享")) }
        .onChange(of: host.invitation) { _, _ in showingCode = false }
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
                SettingsLabel(title: l("Chrome extension", "Chrome 扩展"),
                              detail: l("Translates pages and selections and captions tabs, using the same model.", "翻译网页和选中文字，并为标签页生成字幕，共用同一个模型。"),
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
                    SettingsLabel(title: l("Install in Chrome", "安装到 Chrome"),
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
