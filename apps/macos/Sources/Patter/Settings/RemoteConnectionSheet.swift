import AppKit
import SwiftUI

struct RemoteConnectionSheet: View {
    /// The new device, and whether to translate with it from now on.
    let onConnect: (RemoteProfile, Bool)->Void
    @Environment(\.dismiss) private var dismiss
    @State private var standard = false
    @State private var address = ""
    @State private var token = ""
    @State private var name = ""
    @State private var asr = ""
    @State private var preset = ""
    @State private var models: [String] = []
    @State private var accepted = false
    @State private var translates = true
    @State private var mt = ""
    @State private var error = ""
    @State private var testResult = ""
    @State private var task: Task<Void,Never>?
    @StateObject private var discovery = RemoteDiscovery()
    @State private var nearby: URL?
    var body: some View {
        VStack(alignment:.leading,spacing:16) {
            Text(l("Connect a device", "连接推理设备")).font(.title2.bold())
            Picker("",selection:$standard) {
                Text(l("Patter pairing", "Patter 配对")).tag(false)
                Text(l("Compatible endpoint", "兼容端点")).tag(true)
            }.pickerStyle(.segmented)
            Form {
                if standard {
                    Picker(l("Service", "服务"),selection:$preset) {
                        Text(l("Other", "其他")).tag("")
                        ForEach(EndpointPreset.all) { Text($0.name).tag($0.id) }
                    }.onChange(of:preset) { old,value in
                        guard let choice = EndpointPreset.all.first(where:{ $0.id == value }) else { return }
                        address = choice.address; models = []
                        if name.isEmpty || name == old { name = choice.name }
                    }
                    TextField(l("Name", "名称"),text:$name)
                    TextField(l("API base URL", "API 地址"),text:$address,prompt:Text("https://host/v1"))
                    SecureField(l("API key", "API 密钥"),text:$token)
                    modelField(l("Translation model", "翻译模型 ID"),$mt)
                    modelField(l("Transcription model", "听写模型 ID"),$asr)
                    Toggle(l("Use for translation now", "立即用于翻译"),isOn:$translates).disabled(mt.isEmpty)
                } else {
                    if discovery.searching {
                        Picker(l("Nearby Mac", "附近的 Mac"),selection:$nearby) {
                            Text(l("Use address from link", "使用链接中的地址")).tag(Optional<URL>.none)
                            ForEach(discovery.devices.keys.sorted(),id:\.self) { name in
                                Text(name).tag(discovery.devices[name])
                            }
                        }
                        if let failure = discovery.failure { Text(failure).font(.caption).foregroundStyle(.secondary) }
                    } else {
                        Button(l("Find nearby Macs", "查找附近的 Mac")) { discovery.start() }
                    }
                    SecureField(l("Pairing link", "配对链接"),text:$address)
                }
            }
            if standard, exposure == .thirdParty { disclosure }
            if !error.isEmpty { Text(error).font(.callout).foregroundStyle(.red) }
            if !testResult.isEmpty { Text(testResult).font(.callout).textSelection(.enabled) }
            HStack {
                if standard {
                    Menu(l("Test endpoint", "测试端点")) {
                        Button(l("List models", "获取模型列表")) { probe(0) }
                        Button(l("Test audio format", "测试音频格式")) { probe(1) }.disabled(asr.isEmpty || (exposure == .thirdParty && !accepted))
                        Button(l("Translate sample text", "翻译示例文本")) { probe(2) }.disabled(mt.isEmpty || (exposure == .thirdParty && !accepted))
                    }.fixedSize().disabled(address.isEmpty || task != nil)
                }
                if task != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button(l("Cancel", "取消")) { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button(l("Connect", "连接")) { connect() }.keyboardShortcut(.defaultAction)
                    .disabled(task != nil || address.isEmpty || (standard && ((asr.isEmpty && mt.isEmpty) || (exposure == .thirdParty && !accepted))))
            }
        }.padding(24).frame(width:460)
        .onChange(of:host) { _,_ in accepted = false }
        .onChange(of:standard) { _,_ in accepted = false }
        .onDisappear { task?.cancel(); discovery.stop() }
    }
    private var exposure: EndpointExposure? {
        (try? RemoteProfile.address(address)).map { RemoteProfile(name:name,baseURL:$0).exposure }
    }
    /// What leaves the Mac, in plain words, before anything does.
    private var disclosure: some View {
        VStack(alignment:.leading,spacing:8) {
            Label(l("This service is outside your Mac", "此服务不在你的 Mac 上"),systemImage:"arrow.up.forward.circle").font(.headline)
            Text(l("Text you translate goes to \(host): selections, clipboard text, web pages, screen text and captions. With a transcription model, recorded audio goes there too. The service may store it under its own privacy policy and charge for tokens. Your API key stays in the Keychain.",
                   "你翻译的内容会发送至 \(host)，包括选中文字、剪贴板、网页、屏幕文字和字幕。如果填写了听写模型，录制的音频也会发送。该服务可能按其隐私政策留存数据，并按用量收费。API 密钥保存在钥匙串中。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Toggle(l("I understand, and want to use this service", "我已了解，并希望使用此服务"),isOn:$accepted)
        }
        .padding(12).background(Color.orange.opacity(0.1),in:RoundedRectangle(cornerRadius:10))
    }
    private var host: String { URL(string:address.trimmingCharacters(in:.whitespacesAndNewlines))?.host ?? "" }

    private func modelField(_ title:String,_ value:Binding<String>) -> some View {
        LabeledContent(title) {
            HStack(spacing:4) {
                TextField(title,text:value).labelsHidden()
                Menu {
                    if models.isEmpty { Button(l("Get Models from Service", "从服务获取模型")) { probe(0) } }
                    ForEach(models,id:\.self) { id in Button(id) { value.wrappedValue = id } }
                } label: { Image(systemName:"list.bullet") }
                .menuStyle(.borderlessButton).fixedSize().disabled(address.isEmpty || task != nil)
                .accessibilityLabel(l("Choose a model", "选择模型"))
            }
        }
    }
    private func probe(_ type:Int) {
        error = ""; testResult = ""
        task = Task {
            defer { task = nil }
            do {
                let profile = RemoteProfile(name:name,baseURL:try RemoteProfile.address(address),asrModel:asr,mtModel:mt)
                let client = try RemoteEndpoint(profile,token:token)
                switch type {
                case 0:
                    models = try await client.models().sorted()
                    testResult = l("Found \(models.count) models. Choose one from the list button.", "找到 \(models.count) 个模型，请从列表按钮中选择。")
                case 1:
                    _ = try await client.transcribe(Array(repeating:0,count:8000))
                    testResult = l("Endpoint accepted 16 kHz WAV audio.", "端点已接受 16 kHz WAV 音频。")
                default: testResult = try await client.translate("The library is open.",to:"Chinese")
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
    private func connect() {
        error = ""
        task = Task {
            defer { task = nil }
            do {
                var profile:RemoteProfile
                let credential:String
                if standard {
                    let url = try RemoteProfile.address(address)
                    profile = RemoteProfile(name:name.isEmpty ? (url.host ?? "Endpoint") : name, baseURL:url, asrModel:asr, mtModel:mt)
                    credential = token
                } else {
                    guard var parts = URLComponents(string:address.trimmingCharacters(in:.whitespacesAndNewlines)),
                          parts.scheme == "patter-pair", let host = parts.host, parts.user == nil, parts.password == nil,
                          let pin = parts.queryItems?.first(where:{$0.name=="pin"})?.value, pin.count == 64, pin.allSatisfy(\.isHexDigit),
                          let code = parts.queryItems?.first(where:{$0.name=="code"})?.value, code.count == 64, code.allSatisfy(\.isHexDigit)
                    else { throw PatterError(l("Paste the link generated on the host Mac.", "请粘贴在主机 Mac 上生成的配对链接。")) }
                    parts.scheme = "https"; parts.query = nil; parts.path = "/v1"
                    guard let url = parts.url else { throw PatterError(l("Invalid endpoint.", "端点地址无效。")) }
                    profile = RemoteProfile(name:host, baseURL:nearby ?? url, pin:pin.lowercased())
                    credential = try await RemoteEndpoint(profile,token:"").pair(code:code)
                    let models = try await RemoteEndpoint(profile,token:credential).models()
                    if !models.contains("patter-asr") { profile.asrModel = "" }
                    if !models.contains("patter-mt") { profile.mtModel = "" }
                }
                try Task.checkCancellation()
                try RemoteCredentials.set(credential,id:profile.id)
                onConnect(profile, standard && translates && !profile.mtModel.isEmpty)
                dismiss()
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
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
