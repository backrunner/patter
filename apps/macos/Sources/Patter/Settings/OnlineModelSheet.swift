import Foundation
import SwiftUI

/// Sets up a service or another Mac in the order you decide things: which one, its key, then a model
/// from its own list. Nothing but the key is sent before the privacy notice is accepted.
struct OnlineModelSheet: View {
    enum Service: Identifiable, Equatable {
        case preset(EndpointPreset), other, mac
        var id: String { title }
        var title: String {
            switch self {
            case .preset(let preset): preset.name
            case .other: l("Other Service", "其他服务")
            case .mac: l("Another Mac", "另一台 Mac")
            }
        }
        var icon: String {
            switch self {
            case .preset(let preset): preset.address.contains("localhost") ? "laptopcomputer" : "cloud"
            case .other: "link"
            case .mac: "desktopcomputer"
            }
        }
    }
    enum Start: Identifiable {
        case choose, new(Service), edit(RemoteProfile)
        var id: String {
            switch self { case .choose: "choose"; case .new(let service): service.id; case .edit(let profile): profile.id.uuidString }
        }
    }

    let start: Start
    /// Fixed when opened from a task. Otherwise the sheet asks.
    let fixedKind: String?
    let running: Bool
    /// The finished profile and the task it was set up for.
    let onSave: (RemoteProfile, String) throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kind: String
    @State private var service: Service?
    @State private var address = ""
    @State private var name = ""
    @State private var token = ""
    @State private var models: [String]?
    @State private var query = ""
    @State private var model = ""
    @State private var accepted = false
    @State private var error: String?
    @State private var untested = false
    @State private var task: Task<Void, Never>?
    @StateObject private var discovery = RemoteDiscovery()
    @State private var nearby: URL?

    init(start: Start, kind: String?, running: Bool, models: [String]? = nil, model: String = "", onSave: @escaping (RemoteProfile, String) throws -> Void) {
        self.start = start; fixedKind = kind; self.running = running; self.onSave = onSave
        _kind = State(initialValue: kind ?? "mt")
        _models = State(initialValue: models)
        _model = State(initialValue: model)
        switch start {
        case .choose: break
        case .new(let service):
            _service = State(initialValue: service)
            if case .preset(let preset) = service { _address = State(initialValue: preset.address); _name = State(initialValue: preset.name) }
        case .edit(let profile):
            _service = State(initialValue: EndpointPreset.all.first { $0.address == profile.baseURL.absoluteString }.map { .preset($0) } ?? .other)
            _address = State(initialValue: profile.baseURL.absoluteString); _name = State(initialValue: profile.name)
            _model = State(initialValue: profile.model(for: kind ?? "mt"))
        }
    }

    private var editing: RemoteProfile? { if case .edit(let profile) = start { profile } else { nil } }
    private var exposure: EndpointExposure? { (try? RemoteProfile.address(address)).map { RemoteProfile(name: name, baseURL: $0).exposure } }
    private var host: String { (try? RemoteProfile.address(address))?.host ?? "" }
    /// A server on this Mac needs no key, so there is nothing to wait for.
    private var connectsByItself: Bool { if case .preset = service { exposure == .thisMac } else { false } }
    /// Agreeing once per service and task is enough, so changing only the model doesn't ask again.
    private var needsConsent: Bool {
        guard service != .mac, exposure == .thirdParty else { return false }
        return editing.map { $0.model(for: kind).isEmpty || $0.baseURL.host != host } ?? true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let service {
                if service == .mac { pairing } else { connection(service) }
            } else {
                ServiceTiles(onPick: open)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            footer
        }
        .padding(22).frame(width: 480).tint(.patter)
        .onAppear { if models == nil, editing != nil || connectsByItself { connect() } }
        .onChange(of: kind) { _, kind in model = editing?.model(for: kind) ?? ""; query = ""; accepted = false }
        .onChange(of: address) { _, _ in models = editing == nil ? nil : models; accepted = false; untested = false }
        .onChange(of: model) { _, _ in untested = false; error = nil }
        .onDisappear { task?.cancel(); discovery.stop() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if case .choose = start, service != nil {
                Button { reset() } label: { Image(systemName: "chevron.left").fontWeight(.semibold) }
                    .buttonStyle(QuietButtonStyle()).padding(.leading, -8)
                    .help(l("Back", "返回")).accessibilityLabel(l("Back", "返回"))
            }
            Text(service.map { editing?.name ?? $0.title } ?? l("Add a service or Mac", "添加服务或 Mac")).font(.title3.weight(.semibold))
            Spacer()
            if fixedKind == nil, service != nil {
                Picker(l("Use it for", "用于"), selection: $kind) {
                    Text(ModelText.title("mt")).tag("mt"); Text(ModelText.title("asr")).tag("asr")
                }.pickerStyle(.segmented).fixedSize().labelsHidden()
            }
        }
    }

    // MARK: A service

    @ViewBuilder private func connection(_ service: Service) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if service == .other {
                field(l("Address", "地址")) { TextField("", text: $address, prompt: Text(verbatim: "https://host/v1")).labelsHidden() }
                field(l("Name", "名称")) { TextField("", text: $name, prompt: Text(host.isEmpty ? l("Optional", "可选") : host)).labelsHidden() }
            }
            field(exposure == .thirdParty || exposure == nil ? l("API key", "API 密钥") : l("API key, if it needs one", "API 密钥（如需要）")) {
                HStack(spacing: 8) {
                    SecureField("", text: $token, prompt: Text(editing == nil ? "" : l("Saved in the Keychain", "已保存在钥匙串中"))).labelsHidden().onSubmit(connect)
                    if task != nil, models == nil { ProgressView().controlSize(.small) }
                    Button(models == nil ? l("Connect", "连接") : l("Refresh", "刷新"), action: connect)
                        .disabled(task != nil || address.isEmpty || exposure == .thirdParty && token.isEmpty && editing == nil)
                }
            }
            if models != nil || error != nil || editing != nil { modelList }
            if needsConsent, !model.isEmpty { disclosure }
        }
    }

    private func field(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.medium))
            content().textFieldStyle(.roundedBorder).accessibilityLabel(title)
        }
    }

    private var modelList: some View {
        let found = OnlineModelList.search(query, in: models ?? [], for: kind)
        let typed = query.trimmingCharacters(in: .whitespaces)
        return field(kind == "mt" ? l("Translation model", "翻译模型") : l("Transcription model", "听写模型")) {
            VStack(spacing: 6) {
                TextField("", text: $query, prompt: Text(l("Search, or enter a model’s name", "搜索，或输入模型名称"))).labelsHidden()
                    .onSubmit { if let only = found.first, found.count == 1 { model = only } else if !typed.isEmpty { model = typed } }
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            // The current choice stays visible even when the service no longer lists it.
                            if !model.isEmpty, !found.contains(model), typed.isEmpty { option(model) }
                            ForEach(found, id: \.self) { option($0) }
                            if !typed.isEmpty, !found.contains(typed) { option(typed, title: l("Use “\(typed)”", "使用“\(typed)”")) }
                        }.padding(4)
                    }
                    .onAppear { if !model.isEmpty { reader.scrollTo(model, anchor: .center) } }
                }
                .frame(height: 150)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func option(_ id: String, title: String? = nil) -> some View {
        let chosen = id == model
        return Button { model = id } label: {
            HStack(spacing: 7) {
                Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.patterText).opacity(chosen ? 1 : 0)
                Text(title ?? id).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 7).padding(.vertical, 5)
            .background(chosen ? Color.patter.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).id(title == nil ? id : "typed").accessibilityAddTraits(chosen ? .isSelected : [])
    }

    /// What leaves the Mac, in plain words, before anything does.
    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(kind == "mt" ? l("Your text will leave this Mac", "文字将离开此 Mac") : l("Your audio will leave this Mac", "音频将离开此 Mac"))
            } icon: { Image(systemName: "arrow.up.forward.circle.fill").foregroundStyle(.orange) }
                .font(.headline)
            Text(kind == "mt"
                 ? l("Everything you translate goes to \(host): selections, clipboard text, web pages, screen text and captions. It may keep them under its own privacy policy, and charge for them.",
                     "你翻译的所有内容都会发送至 \(host)，包括选中文字、剪贴板、网页、屏幕文字和字幕。该服务可能按其隐私政策留存数据，并按用量收费。")
                 : l("Audio that Patter captions goes to \(host). It may keep it under its own privacy policy, and charge for it.",
                     "Patter 生成字幕所用的音频会发送至 \(host)。该服务可能按其隐私政策留存数据，并按用量收费。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle(l("I understand", "我已了解"), isOn: $accepted)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: Another Mac

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(l("On the other Mac, open Patter’s Connections, share its models and create a pairing link. Then paste it here.",
                   "在另一台 Mac 上打开 Patter 的「连接」，共享模型并生成配对链接，然后粘贴到此处。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            field(l("Pairing link", "配对链接")) { SecureField("", text: $address).labelsHidden() }
            if discovery.searching {
                Picker(l("Nearby Mac", "附近的 Mac"), selection: $nearby) {
                    Text(l("Use address from link", "使用链接中的地址")).tag(Optional<URL>.none)
                    ForEach(discovery.devices.keys.sorted(), id: \.self) { Text($0).tag(discovery.devices[$0]) }
                }
                if let failure = discovery.failure { Text(failure).font(.caption).foregroundStyle(.secondary) }
            } else {
                Button(l("Can’t reach it? Find nearby Macs", "无法连接？查找附近的 Mac")) { discovery.start() }.buttonStyle(PatterLinkStyle())
            }
        }
    }

    // MARK: Finishing

    private var footer: some View {
        HStack(spacing: 8) {
            if task != nil, models != nil || service == .mac {
                ProgressView().controlSize(.small)
                Text(service == .mac ? l("Pairing…", "正在配对…") : l("Trying it once…", "正在试用…")).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button(l("Cancel", "取消")) { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            if service != nil {
                Button(saveTitle) { service == .mac ? pair() : save() }.glassButtonStyle(prominent: true).keyboardShortcut(.defaultAction)
                    .disabled(task != nil || address.isEmpty || service != .mac && (model.isEmpty || needsConsent && !accepted))
            }
        }
    }
    private var saveTitle: String {
        if untested { return l("Use Anyway", "仍然使用") }
        if running { return l("Save", "保存") }
        return editing == nil ? l("Add and Use", "添加并使用") : l("Use This Model", "使用此模型")
    }

    private func open(_ picked: Service) {
        service = picked; error = nil
        if case .preset(let preset) = picked { address = preset.address; name = preset.name } else { address = ""; name = "" }
        if connectsByItself { connect() }
    }
    private func reset() {
        task?.cancel()
        service = nil; address = ""; name = ""; token = ""; models = nil; model = ""; query = ""; error = nil
    }

    private func profile() throws -> RemoteProfile {
        let url = try RemoteProfile.address(address)
        var profile = editing ?? RemoteProfile(name: "", baseURL: url, asrModel: "", mtModel: "")
        profile.baseURL = url
        profile.name = name.isEmpty ? url.host ?? "Endpoint" : name
        if !model.isEmpty { profile.setModel(model, for: kind) }
        return profile
    }
    private func credential() throws -> String { token.isEmpty ? try editing.map { try RemoteCredentials.read($0.id) } ?? "" : token }

    private func run(_ work: @escaping () async throws -> Void) {
        error = nil
        task = Task {
            defer { task = nil }
            do { try await work() } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func connect() {
        guard task == nil else { return }
        run { models = try await RemoteEndpoint(profile(), token: credential()).models() }
    }

    /// Tries the model once with a sample, so a wrong key or model shows up here and not in the middle of a page.
    private func save() {
        let skip = untested
        run {
            let profile = try profile(), credential = try credential()
            if !skip {
                do {
                    let endpoint = try RemoteEndpoint(profile, token: credential)
                    if kind == "mt" { _ = try await endpoint.translate("The library is open.", to: "Chinese") }
                    else { _ = try await endpoint.transcribe(Array(repeating: 0, count: 8000)) }
                } catch { untested = !Task.isCancelled; throw error }
            }
            try finish(profile, credential)
        }
    }

    private func finish(_ profile: RemoteProfile, _ credential: String) throws {
        try Task.checkCancellation()
        if editing == nil || !token.isEmpty { try RemoteCredentials.set(credential, id: profile.id) }
        try onSave(profile, kind)
        dismiss()
    }

    private func pair() {
        run {
            guard var parts = URLComponents(string:address.trimmingCharacters(in:.whitespacesAndNewlines)),
                  parts.scheme == "patter-pair", let host = parts.host, parts.user == nil, parts.password == nil,
                  let pin = parts.queryItems?.first(where:{$0.name=="pin"})?.value, pin.count == 64, pin.allSatisfy(\.isHexDigit),
                  let code = parts.queryItems?.first(where:{$0.name=="code"})?.value, code.count == 64, code.allSatisfy(\.isHexDigit)
            else { throw PatterError(l("Paste the link generated on the host Mac.", "请粘贴在主机 Mac 上生成的配对链接。")) }
            parts.scheme = "https"; parts.query = nil; parts.path = "/v1"
            guard let url = parts.url else { throw PatterError(l("Invalid endpoint.", "端点地址无效。")) }
            var profile = RemoteProfile(name:host, baseURL:nearby ?? url, pin:pin.lowercased())
            let credential = try await RemoteEndpoint(profile,token:"").pair(code:code)
            let models = try await RemoteEndpoint(profile,token:credential).models()
            if !models.contains("patter-asr") { profile.asrModel = "" }
            if !models.contains("patter-mt") { profile.mtModel = "" }
            try finish(profile, credential)
        }
    }
}

/// Discovery supplies a reachable address; only the fingerprint transferred
/// in the host's invitation authorizes that address for pairing.
@MainActor private final class RemoteDiscovery: NSObject, ObservableObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    @Published private(set) var searching = false
    @Published private(set) var devices = [String:URL]()
    @Published private(set) var failure:String?
    private let browser = NetServiceBrowser()
    private var services = [String:NetService]()
    func start() {
        guard !searching else { return }
        searching = true; failure = nil
        browser.delegate = self
        browser.searchForServices(ofType:"_patter._tcp.", inDomain:"local.")
    }
    func stop() {
        browser.stop()
        for service in services.values { service.stop() }
        services.removeAll(); devices.removeAll(); searching = false
    }
    func netServiceBrowser(_ browser:NetServiceBrowser, didFind service:NetService, moreComing:Bool) {
        services[service.name] = service; service.delegate = self; service.resolve(withTimeout:5)
    }
    func netServiceBrowser(_ browser:NetServiceBrowser, didRemove service:NetService, moreComing:Bool) {
        services.removeValue(forKey:service.name)?.stop(); devices.removeValue(forKey:service.name)
    }
    func netServiceDidResolveAddress(_ service:NetService) {
        guard let host = service.hostName, service.port > 0 else { return }
        var components = URLComponents(); components.scheme = "https"; components.host = host.hasSuffix(".") ? String(host.dropLast()) : host
        components.port = service.port; components.path = "/v1"
        devices[service.name] = components.url
    }
    func netServiceBrowser(_ browser:NetServiceBrowser, didNotSearch errorDict:[String:NSNumber]) {
        failure = l("Nearby discovery is unavailable. Paste a pairing link.", "附近设备发现不可用，请粘贴配对链接。")
    }
}
