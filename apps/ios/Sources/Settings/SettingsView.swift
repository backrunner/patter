import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Preferences
    @State private var problem: String?
    @State private var confirmCancel = false
    @State private var confirmReset = false

    init(initial: Preferences) { _draft = State(initialValue: initial) }

    var body: some View {
        @Bindable var app = app
        NavigationStack(path: $app.settingsPath) {
            Form {
                Section(l("Engines", "引擎")) {
                    item(.text, "translate", draft.text.title)
                    item(.speech, "waveform", draft.speech.title)
                    item(.photo, "text.viewfinder", draft.ocr.title)
                    item(.youtube, "play.rectangle", draft.youTube?.configured == true ? "Gemini" : l("Optional", "可选"))
                    item(.general, "square.stack.3d.up", draft.general.host)
                }
                Section {
                    item(.models, "arrow.down.circle", "\(app.service.models.installed.count)")
                    item(.mac, "desktopcomputer", draft.mac?.profile.name ?? "")
                }
                Section {
                    Toggle(isOn: $draft.furigana) { Label(l("Japanese readings", "日语假名注音"), systemImage: "character.ja") }
                    Toggle(isOn: $draft.saveHistory) { Label(l("Save history", "保存历史记录"), systemImage: "clock") }
                }
                Section {
                    item(.data, "arrow.left.arrow.right")
                    item(.privacy, "hand.raised")
                    NavigationLink { AboutView() } label: { Label(l("About Patter", "关于 Patter"), systemImage: "info.circle") }
                }
                Section {
                    Button(l("Reset settings", "重置设置"), role: .destructive) { confirmReset = true }
                }
            }
            .navigationTitle(l("Settings", "设置")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(l("Cancel", "取消")) {
                        if draft == app.settings { dismiss() }
                        else { confirmCancel = true }
                    }
                }
                ToolbarItem(placement: .confirmationAction) { saveButton }
            }
            .navigationDestination(for: SettingsPage.self) { page in
                destination(page)
                    .navigationTitle(page.title).navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { saveButton } }
            }
            .confirmationDialog(l("Discard changes?", "放弃更改？"), isPresented: $confirmCancel, titleVisibility: .visible) {
                Button(l("Discard", "放弃"), role: .destructive) { dismiss() }
            }
            .confirmationDialog(l("Remove connections and restore defaults?", "清除连接并恢复默认设置？"),
                                isPresented: $confirmReset, titleVisibility: .visible) {
                Button(l("Reset", "重置"), role: .destructive) {
                    do { try app.reset(); dismiss() }
                    catch { problem = error.localizedDescription }
                }
            } message: { Text(l("Downloaded models, words, and history will remain.", "保留已下载的模型、单词本和历史记录。")) }
            .alert(l("Settings", "设置"), isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button(l("OK", "好"), role: .cancel) {}
            } message: { Text(problem ?? "") }
        }
        .interactiveDismissDisabled(draft != app.settings)
        .onDisappear {
            app.pendingPairing = ""
            app.pendingConfiguration = ""
        }
    }

    private var saveButton: some View {
        Button(l("Done", "完成")) {
            do {
                try draft.validate()
                try app.save(draft)
                dismiss()
            } catch { problem = error.localizedDescription }
        }.accessibilityIdentifier("settings.save")
    }

    @ViewBuilder private func destination(_ page: SettingsPage) -> some View {
        switch page {
        case .text: TextSettings(draft: $draft)
        case .speech: SpeechSettings(draft: $draft)
        case .photo: PhotoSettings(draft: $draft)
        case .youtube: YouTubeSettings(draft: $draft)
        case .general:
            Form {
                ConnectionFields(connection: $draft.general)
                Section {
                    Text(l("Translation, image reading and full-image translation can share this connection. Enable it separately in each engine.",
                           "翻译、图片识别和整图翻译可共用此连接。请在相应引擎中单独启用。"))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        case .models: ModelsView(draft: $draft)
        case .mac: PairingView(draft: $draft)
        case .data: TransferView(draft: $draft)
        case .privacy: PrivacyView(draft: $draft)
        }
    }

    private func item(_ page: SettingsPage, _ icon: String, _ detail: String = "") -> some View {
        NavigationLink(value: page) {
            HStack {
                Label(page.title, systemImage: icon).layoutPriority(1)
                Spacer(minLength: 8)
                if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
            }
        }.accessibilityIdentifier("settings." + page.rawValue)
    }
}

private struct EnginePicker<E: EngineChoice>: View {
    @Binding var choice: E
    var body: some View {
        Picker(l("Engine", "引擎"), selection: $choice) {
            ForEach(Array(E.allCases), id: \.self) { option in Text(option.title).tag(option) }
        }
        .accessibilityIdentifier("engine." + String(describing: E.self))
    }
}

private struct ModelLink: View {
    @Environment(AppModel.self) private var app
    let id: String
    var body: some View {
        let ready = app.service.models.installed.contains(id)
        NavigationLink(value: SettingsPage.models) {
            Label(ready ? l("Installed", "已安装") : l("Download model", "下载模型"),
                  systemImage: ready ? "checkmark.circle" : "arrow.down.circle")
        }
    }
}

private struct TextSettings: View {
    @Binding var draft: Preferences
    var body: some View {
        Form {
            Section {
                EnginePicker(choice: $draft.text)
                switch draft.text {
                case .mlx: ModelLink(id: ModelLibrary.mt)
                case .mac: NavigationLink(SettingsPage.mac.title, value: SettingsPage.mac)
                case .general: NavigationLink(SettingsPage.general.title, value: SettingsPage.general)
                default: EmptyView()
                }
            } footer: {
                switch draft.text {
                case .apple: Text(l("Translation runs on device. Apple may ask to download language packs.",
                                    "翻译在设备上进行，首次使用可能需要下载语言包。"))
                case .mlx: Text(l("Runs locally with MLX on iPhone or iPad.", "在 iPhone 或 iPad 上使用 MLX 本地推理。"))
                case .mac: Text(l("Pairs with Patter on your Mac to translate text.", "将需要翻译的文字交给配对的 Mac 处理。"))
                case .general, .custom: Text(l("Only text is sent to this translation service.", "此翻译引擎只会收到文字。"))
                }
            }
            if draft.text == .custom { ConnectionFields(connection: $draft.translator) }
            if [.general, .custom].contains(draft.text) {
                Section {
                    Toggle(l("Structured response", "结构化返回"), isOn: $draft.structured)
                } footer: {
                    Text(l("Use for models that return a translation field in JSON.", "适用于在 JSON 中返回 translation 字段的模型。"))
                }
            }
        }
    }
}

private struct SpeechSettings: View {
    @Binding var draft: Preferences
    var body: some View {
        Form {
            Section {
                EnginePicker(choice: $draft.speech)
                if let id = draft.speech.modelID { ModelLink(id: id) }
                if draft.speech == .mac { NavigationLink(SettingsPage.mac.title, value: SettingsPage.mac) }
            } footer: {
                switch draft.speech {
                case .apple:
                    Text(l("Uses only on-device recognition. Availability depends on language and installed speech resources.",
                           "仅使用设备端语音识别，支持程度取决于语言和已安装的语音资源。"))
                case .custom:
                    Text(l("Record, then transcribe. After each pause, the speech segment is sent to the audio/transcriptions endpoint.",
                           "录后转写。每次停顿后将这一段语音交给 audio/transcriptions 接口。"))
                case .mac:
                    Text(l("Sends speech segments to your paired Mac for live transcription.", "将语音片段交给配对的 Mac 实时转写。"))
                case .senseVoice:
                    Text(l("Local recognition for Chinese, Cantonese, English, Japanese and Korean.", "在本机识别中文、粤语、英语、日语和韩语。"))
                case .mlx, .whisper:
                    Text(l("Transcribe locally. Low Power Mode pauses intermediate results.", "在本机转写。低电量模式下仅显示定稿。"))
                }
            }
            if draft.speech == .custom { ConnectionFields(connection: $draft.transcriber, formats: false) }
        }
    }
}

private struct PhotoSettings: View {
    @Binding var draft: Preferences
    var body: some View {
        Form {
            Section {
                EnginePicker(choice: $draft.ocr)
                if draft.ocr == .paddle { ModelLink(id: "ppocr-v6-small") }
                if draft.ocr == .general { NavigationLink(SettingsPage.general.title, value: SettingsPage.general) }
            } header: {
                Text(l("Read text", "识别文字"))
            } footer: {
                if draft.ocr == .vision || draft.ocr == .paddle {
                    Text(l("Reads photos on the device. Only recognized text goes to the translation engine.",
                           "本机识别图片，只把识别出的文字交给翻译引擎。"))
                } else if draft.ocr.hasBoxes {
                    Text(l("Sends an image to the OCR service. Translations can be placed on the original.",
                           "需要将图片发给识别服务，支持在原图上显示译文。"))
                } else {
                    Text(l("Sends an image for a text transcript. Results appear in Lines.", "将图片发给识别服务，结果以逐行列表显示。"))
                }
            }
            switch draft.ocr {
            case .custom: ConnectionFields(connection: $draft.image)
            case .qwen:
                Section("Qwen-OCR") {
                    Picker(l("Region", "地域"), selection: Binding(get: { draft.qwen.endpoint }, set: { draft.qwen.editAddress($0) })) {
                        Text(l("International", "国际")).tag(Connection.qwen.endpoint)
                        Text(l("China", "中国内地")).tag(Connection.qwen.endpoint.replacingOccurrences(of: "-intl", with: ""))
                    }
                    Picker(l("Model", "模型"), selection: $draft.qwen.model) {
                        Text("qwen3.5-ocr").tag("qwen3.5-ocr")
                        Text("qwen-vl-ocr-latest").tag("qwen-vl-ocr-latest")
                    }
                    CredentialField(value: $draft.qwen.key)
                }
            case .jina:
                Section("Jina OCR") { CredentialField(value: $draft.jina.key) }
            default: EmptyView()
            }
            Section {
                EnginePicker(choice: $draft.vision)
                if draft.vision == .general { NavigationLink(SettingsPage.general.title, value: SettingsPage.general) }
            } header: { Text(l("Full image translation", "整图翻译")) }
            footer: { Text(l("Choose a model with image input. It receives the whole photo when you use Full image.",
                             "请选择支持图片输入的模型。使用整图翻译时，该模型会收到整张照片。")) }
            if draft.vision == .custom { ConnectionFields(connection: $draft.visual) }
        }
    }
}
