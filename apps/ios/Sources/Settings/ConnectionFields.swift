import SwiftUI

extension Preferences {
    func validate() throws {
        try youTube?.validate()
        for value in [general, translator, transcriber, image, visual, qwen, jina] {
            if !value.endpoint.trimmed.isEmpty { _ = try value.base() }
            if !value.key.isEmpty && value.endpoint.trimmed.isEmpty {
                throw PatterError(l("Enter a server address for each API key.", "请为每个 API 密钥指定服务地址。"))
            }
        }
        guard [Connection.qwen.endpoint, Connection.qwen.endpoint.replacingOccurrences(of: "-intl", with: "")].contains(qwen.endpoint),
              ["qwen3.5-ocr", "qwen-vl-ocr-latest"].contains(qwen.model), jina.endpoint == Connection.jina.endpoint,
              jina.model == Connection.jina.model else { throw PatterError(l("Check the image service.", "请检查图片识别服务。")) }
        if text == .mac && mac?.profile.mtModel.isEmpty != false {
            throw PatterError(l("Pair a Mac with translation enabled first.", "请先配对一台启用了翻译的 Mac。"))
        }
        if speech == .mac && mac?.profile.asrModel.isEmpty != false {
            throw PatterError(l("Pair a Mac with transcription enabled first.", "请先配对一台启用了转写的 Mac。"))
        }
    }
}

struct CredentialField: View {
    @Binding var value: String
    var body: some View {
        SecureField(l("API key", "API 密钥"), text: $value)
            .privacySensitive().textInputAutocapitalization(.never)
            .autocorrectionDisabled().accessibilityIdentifier("connection.key")
    }
}

struct ConnectionFields: View {
    @Environment(AppModel.self) private var app
    @Binding var connection: Connection
    var formats = true
    @State private var loading: Task<Void, Never>?
    @State private var results = [String]()
    @State private var sheet = false
    @State private var problem: String?
    @State private var search = ""
    @State private var removedKey = false

    var body: some View {
        Section {
            if formats {
                Picker(l("API format", "接口格式"), selection: $connection.format) {
                    ForEach(ServiceFormat.allCases) { item in Text(item.title).tag(item) }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(l("Base URL", "服务地址")).font(.caption).foregroundStyle(.secondary)
                TextField("https://…/v1", text: Binding(get: { connection.endpoint }, set: {
                    let hadKey = !connection.key.isEmpty
                    connection.editAddress($0)
                    if hadKey && connection.key.isEmpty { removedKey = true }
                })).keyboardType(.URL).textInputAutocapitalization(.never)
                    .autocorrectionDisabled().accessibilityIdentifier("connection.endpoint")
            }
            CredentialField(value: $connection.key)
            VStack(alignment: .leading, spacing: 6) {
                Text(l("Model", "模型")).font(.caption).foregroundStyle(.secondary)
                TextField(l("Model ID", "模型 ID"), text: $connection.model)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("connection.model")
            }
            if loading != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Spacer()
                    Button(l("Cancel", "取消")) { cancel() }
                }
            } else {
                Button(l("Browse available models", "获取模型列表"), systemImage: "list.bullet") { fetch() }
                    .disabled((try? connection.base()) == nil).accessibilityIdentifier("connection.models")
            }
            if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
        } header: { Text(l("Connection", "连接")) } footer: {
            Text(removedKey && connection.key.isEmpty
                 ? l("The server changed. Re-enter the key for this address.", "服务器已更换，请为此地址重新填写密钥。")
                 : l("You can type the model ID if the server doesn’t provide a list. Keys are kept in this device’s Keychain.",
                     "服务不支持列出模型时可手动输入 ID。密钥保存在本机钥匙串。"))
        }
        .onChange(of: connection) { _, _ in problem = nil; cancel() }
        .onDisappear { cancel() }
        .sheet(isPresented: $sheet) {
            NavigationStack {
                List(results.filter { search.isEmpty || $0.localizedStandardContains(search) }, id: \.self) { item in
                    Button {
                        connection.model = item
                        sheet = false
                    } label: {
                        HStack {
                            Text(item).foregroundStyle(.primary)
                            Spacer()
                            if connection.model == item { Image(systemName: "checkmark") }
                        }
                    }
                }
                .searchable(text: $search)
                .navigationTitle(l("Models", "模型")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton() } }
            }
        }
    }

    private func fetch() {
        cancel()
        problem = nil
        let value = connection
        loading = Task {
            defer { if !Task.isCancelled { loading = nil } }
            do {
                let response = try await ModelService(connection: value, consent: app.service.consent).models()
                try Task.checkCancellation()
                guard value == connection else { return }
                results = Set(response.filter { !$0.isEmpty && $0.count < 512 && !$0.contains(where: \.isNewline) }).sorted()
                if results.isEmpty { problem = l("No models listed. Enter the ID manually.", "未返回模型，可手动输入 ID。") }
                else { search = ""; sheet = true }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private func cancel() { loading?.cancel(); loading = nil }
}
