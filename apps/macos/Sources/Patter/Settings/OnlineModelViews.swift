import SwiftUI

/// What the models page needs to know about services and other Macs.
struct OnlineModels {
    var config = RemoteConfiguration()
    var apply: (RemoteConfiguration) throws -> Void = { _ in }
    var forget: (UUID) throws -> Void = { _ in }
}
extension OnlineModels {
    @MainActor init(_ state: AppState) {
        self.init(config: state.remoteConfiguration, apply: { try state.applyRemoteConfiguration($0) }, forget: { try state.forgetDevice($0) })
    }
}

/// Services and Macs that can do one task. Picking one uses it instead of the model on this Mac.
struct OnlineChoiceView<Header: View>: View {
    let kind: String
    let online: OnlineModels
    let running: Bool
    @Binding var viewed: UUID?
    /// Opens the sheet, for a new service or to change one.
    let onOpen: (OnlineModelSheet.Start) -> Void
    @ViewBuilder let header: Header
    @State private var removing: RemoteProfile?
    @State private var problem: String?

    private var inUse: RemoteProfile? { online.config.device(for: kind) }

    var body: some View {
        if online.config.devices.isEmpty {
            Section {
                ServiceTiles { onOpen(.new($0)) }.padding(.vertical, 6)
            } header: { header } footer: {
                SettingsFooter(l("No download or memory needed. What you \(kind == "mt" ? "translate" : "caption") is sent to the service you choose.",
                                 "无需下载，也不占内存。\(kind == "mt" ? "要翻译的文字" : "要听写的音频")会发送至所选服务。"))
            }
        } else {
            Section {
                ForEach(online.config.devices) { row($0) }
                Button { onOpen(.choose) } label: { Label(l("Add Service or Mac…", "添加服务或 Mac…"), systemImage: "plus") }
                    .buttonStyle(PatterLinkStyle())
                if let problem { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
            } header: { header } footer: { if running { RunningNotice() } }
            .confirmationDialog(l("Remove “\(removing?.name ?? "")”?", "移除“\(removing?.name ?? "")”？"),
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing) { device in
                Button(l("Remove", "移除"), role: .destructive) { attempt { try online.forget(device.id) } }
            } message: { _ in
                Text(l("Its saved key is deleted, and work it did moves back to this Mac.", "已保存的密钥会被删除，相关任务改回在此 Mac 上运行。"))
            }
        }
    }

    private func row(_ device: RemoteProfile) -> some View {
        let open = (viewed ?? inUse?.id) == device.id, active = inUse?.id == device.id, model = device.model(for: kind)
        return VStack(alignment: .leading, spacing: 12) {
            Button { pick(device) } label: {
                HStack(spacing: 11) {
                    Image(systemName: open ? "largecircle.fill.circle" : "circle").font(.system(size: 16)).frame(width: 18)
                        .foregroundStyle(open ? AnyShapeStyle(.patter) : AnyShapeStyle(.tertiary))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name).fontWeight(open ? .semibold : .regular)
                        Text(OnlineText.model(device, kind)).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    if active { StatusBadge(text: l("In use", "使用中"), tint: .patterText) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityAddTraits(open ? .isSelected : [])
            if open {
                HStack(spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: OnlineText.icon(device)).foregroundStyle(device.exposure == .thirdParty ? .orange : .secondary).accessibilityHidden(true)
                        Text(OnlineText.destination(device, kind)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }.font(.caption)
                    Spacer(minLength: 8)
                    if model.isEmpty {
                        if device.pin == nil { Button(l("Choose Model…", "选择模型…")) { onOpen(.edit(device)) }.glassButtonStyle(prominent: true).disabled(running) }
                    } else if !active {
                        Button(l("Use", "使用")) { use(device) }.glassButtonStyle(prominent: true).disabled(running)
                    } else if device.pin == nil {
                        Button(l("Change Model…", "更换模型…")) { onOpen(.edit(device)) }.disabled(running)
                    }
                    Menu {
                        if device.pin == nil { Button(l("Model and Key…", "模型与密钥…")) { onOpen(.edit(device)) } }
                        Button(l("Remove…", "移除…"), role: .destructive) { removing = device }
                    } label: { Image(systemName: "ellipsis").frame(width: 14, height: 16) }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(QuietButtonStyle()).fixedSize().disabled(running)
                    .help(l("More", "更多")).accessibilityLabel(l("More for \(device.name)", "\(device.name) 的更多选项"))
                }
                .padding(.leading, 29).transition(.opacity)
            }
        }
        .padding(.vertical, 3)
    }

    /// Your own devices apply at once. A service someone else runs first shows what it would receive.
    private func pick(_ device: RemoteProfile) {
        withAnimation(.snappy) {
            if device.exposure != .thirdParty, !device.model(for: kind).isEmpty, inUse?.id != device.id, !running { use(device) } else { viewed = device.id }
        }
    }
    private func use(_ device: RemoteProfile) {
        var next = online.config
        next.use(device.id, for: kind)
        attempt { try online.apply(next); viewed = nil }
    }
    private func attempt(_ work: () throws -> Void) {
        do { try work(); problem = nil } catch { problem = error.localizedDescription }
    }
}

enum OnlineText {
    static func model(_ device: RemoteProfile, _ kind: String) -> String {
        let model = device.model(for: kind)
        if model.isEmpty { return device.pin == nil ? l("No model chosen for this", "尚未为此任务选择模型") : l("That Mac doesn’t share this", "该 Mac 未共享此功能") }
        return device.pin != nil ? l("Uses the model chosen on that Mac", "使用该 Mac 上所选的模型") : model
    }
    static func icon(_ device: RemoteProfile) -> String {
        switch device.exposure { case .thisMac: "laptopcomputer"; case .network: "desktopcomputer"; case .thirdParty: "arrow.up.forward.circle.fill" }
    }
    static func destination(_ device: RemoteProfile, _ kind: String) -> String {
        let host = device.baseURL.host ?? device.name
        switch device.exposure {
        case .thisMac: return l("Runs on this Mac.", "在此 Mac 上运行。")
        case .network: return l("Stays on your network.", "数据只在你的网络内传输。")
        case .thirdParty: return kind == "mt"
            ? l("Text you translate is sent to \(host), which may charge for it.", "要翻译的文字会发送至 \(host)，可能按用量收费。")
            : l("Recorded audio is sent to \(host), which may charge for it.", "录制的音频会发送至 \(host)，可能按用量收费。")
        }
    }
}

/// Where a model can come from besides this Mac's own list.
struct ServiceTiles: View {
    let onPick: (OnlineModelSheet.Service) -> Void
    var body: some View {
        let presets = EndpointPreset.all
        let mine = presets.filter { $0.address.contains("localhost") }
        VStack(alignment: .leading, spacing: 14) {
            group(l("Online services", "在线服务"), presets.filter { !$0.address.contains("localhost") }.map { .preset($0) } + [.other])
            group(l("Your own devices", "自己的设备"), mine.map { .preset($0) } + [.mac])
        }
    }
    private func group(_ title: String, _ services: [OnlineModelSheet.Service]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            GlassGroup(spacing: 8) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                    ForEach(services) { service in
                        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                        Button { onPick(service) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: service.icon).font(.system(size: 13, weight: .medium)).foregroundStyle(.patterText).frame(width: 18).accessibilityHidden(true)
                                Text(service.title).font(.callout.weight(.medium)).lineLimit(1).minimumScaleFactor(0.85)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 38, alignment: .leading).contentShape(shape)
                        }
                        .buttonStyle(.plain).glassSurface(in: shape, interactive: true)
                    }
                }
            }
        }
    }
}
