import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let patterConfiguration = UTType(importedAs: "io.alkinum.tabitomo.config", conformingTo: .data)
}

struct TransferView: View {
    @Environment(AppModel.self) private var app
    @Binding var draft: Preferences
    @State private var payload = ""
    @State private var password = ""
    @State private var confirmation = ""
    @State private var importing = false
    @State private var exporting = false
    @State private var scan = false
    @State private var qr: QRImage?
    @State private var output: TextDocument?
    @State private var review: SettingsArchive.Preview?
    @State private var problem: String?
    @State private var success = false
    @State private var task: Task<Void, Never>?
    @State private var input = false

    var body: some View {
        Form {
            Section {
                Picker(l("Transfer", "迁移"), selection: $input) {
                    Text(l("Export", "导出")).tag(false)
                    Text(l("Import", "导入")).tag(true)
                }.pickerStyle(.segmented)
            }
            if input {
                Section {
                    Button(l("Open .ttconfig", "打开 .ttconfig 文件"), systemImage: "folder") { importing = true }
                    if QRScanner.supported {
                        Button(l("Scan QR code", "扫描二维码"), systemImage: "qrcode.viewfinder") { scan = true }
                    }
                    CodePhotoButton(problem: $problem) { payload = $0 }
                    PasteButton(payloadType: String.self) { values in payload = values.first ?? "" }
                    if !payload.isEmpty {
                        Label(l("Encrypted configuration loaded", "已载入加密配置"), systemImage: "lock.doc")
                            .foregroundStyle(Color.jadeText).font(.subheadline)
                    }
                }
            }
            Section {
                SecureField(l("Password", "密码"), text: $password).privacySensitive()
                    .accessibilityIdentifier("transfer.password")
                if !input {
                    SecureField(l("Confirm password", "确认密码"), text: $confirmation).privacySensitive()
                        .accessibilityIdentifier("transfer.confirm")
                }
            } footer: {
                Text(input
                     ? l("Preview the model and server choices before applying them. Compatible with Tabitomo v1.",
                         "导入前会预览引擎和服务器，兼容 Tabitomo v1。")
                     : l("Includes encrypted service credentials. Excludes Mac pairing tokens, models, history, words and recordings. Keep the password separately.",
                         "包括加密的服务密钥。排除 Mac 配对凭据、模型文件、记录、单词和录音。请单独保管密码。"))
            }
            Section {
                if input {
                    Button(l("Preview import", "预览导入"), systemImage: "lock.open") { convert(.open) }
                        .disabled(payload.isEmpty || password.isEmpty).accessibilityIdentifier("transfer.preview")
                } else {
                    Button(l("Save encrypted file", "保存加密文件"), systemImage: "square.and.arrow.up") { convert(.file) }
                        .disabled(password.isEmpty || confirmation.isEmpty)
                    Button(l("Show QR code", "生成二维码"), systemImage: "qrcode") { convert(.qr) }
                        .disabled(password.isEmpty || confirmation.isEmpty).accessibilityIdentifier("transfer.qr")
                }
                if success {
                    Label(l("Imported. Tap Done to save.", "已导入，点按「完成」保存。"), systemImage: "checkmark.circle")
                        .foregroundStyle(Color.jadeText).font(.footnote)
                }
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red) }
            }
            #if PATTER_ICLOUD
            CloudSection(draft: $draft)
            #endif
        }
        .disabled(task != nil).overlay { if task != nil { ProgressView() } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.patterConfiguration, .plainText, .data]) { result in
            do { payload = try LocalData.text(at: result.get(), limit: 262144); problem = nil }
            catch { if (error as NSError).code != NSUserCancelledError { problem = error.localizedDescription } }
        }
        .fileExporter(isPresented: $exporting, document: output, contentType: .patterConfiguration,
                      defaultFilename: "Patter.ttconfig") { result in
            if case .failure(let error) = result { problem = error.localizedDescription }
            output = nil
        }
        .sheet(isPresented: $scan) { CodeScanSheet { payload = $0 } }
        .sheet(item: $qr) { item in
            NavigationStack {
                VStack(spacing: 14) {
                    Image(decorative: item.image, scale: 1).resizable().interpolation(.none).scaledToFit()
                        .padding(20).background(.white, in: RoundedRectangle(cornerRadius: 20))
                        .frame(maxWidth: 520).privacySensitive()
                    Text(l("Scan with Patter or Tabitomo. You’ll also need your password.", "使用 Patter 或 Tabitomo 扫码，导入时需输入密码。"))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .contentColumn()
                .navigationTitle(l("Encrypted configuration", "加密配置")).navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton() } }
            }
        }
        .sheet(item: $review) { preview in
            ArchivePreview(preview: preview) {
                draft = preview.preferences
                password = ""
                payload = ""
                success = true
            }
        }
        .onChange(of: input) { _, _ in password = ""; confirmation = ""; success = false; problem = nil }
        .onChange(of: app.pendingConfiguration, initial: true) { _, value in
            if !value.isEmpty { input = true; payload = value; app.pendingConfiguration = "" }
        }
        .onDisappear { task?.cancel(); task = nil }
    }

    private enum Action { case file, qr, open }
    private func convert(_ operation: Action) {
        success = false
        problem = nil
        guard input || password == confirmation else {
            problem = l("Passwords don’t match.", "两次输入的密码不一致。")
            return
        }
        let secret = password, prefs = draft, data = payload
        task = Task {
            defer { if !Task.isCancelled { task = nil } }
            do {
                if operation == .open {
                    let value = try await Task.detached { try SettingsArchive.open(data, password: secret, current: prefs) }.value
                    try Task.checkCancellation()
                    review = value
                } else {
                    let value = try await Task.detached { try SettingsArchive.seal(prefs, password: secret) }.value
                    try Task.checkCancellation()
                    if operation == .file { output = TextDocument(value); exporting = true }
                    else { qr = try QRImage("tabitomo-config:" + value) }
                }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}

struct QRImage: Identifiable {
    let id = UUID()
    let image: CGImage
    init(_ value: String) throws {
        let oversized = PatterError(l("This configuration is too large for one QR code. Save an encrypted file.", "配置过大，请使用加密文件。"))
        guard let cg = TransferCode.image(for: value) else { throw oversized }
        image = cg
    }
}

struct ArchivePreview: View {
    @Environment(\.dismiss) private var dismiss
    let preview: SettingsArchive.Preview
    let apply: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(l("Translation", "翻译"), value: preview.preferences.text.title)
                    LabeledContent(l("Speech", "语音识别"), value: preview.preferences.speech.title)
                    LabeledContent(l("OCR", "文字识别"), value: preview.preferences.ocr.title)
                    LabeledContent(l("Full image", "整图翻译"), value: preview.preferences.vision.title)
                }
                if !preview.hosts.isEmpty {
                    Section(l("Servers", "服务器")) {
                        ForEach(preview.hosts, id: \.self) { host in Text(verbatim: host).font(.callout.monospaced()) }
                    }
                }
                Section {
                    ForEach(preview.warnings, id: \.self) { warning in Text(warning).font(.footnote) }
                    Text(l("Replaces your current engine choices and service keys. Only use a configuration you trust.",
                           "将替换当前引擎选择与服务密钥。请只使用可信来源的配置。")).font(.footnote)
                    Button(l("Apply", "应用配置")) { apply(); dismiss() }.accessibilityIdentifier("transfer.apply")
                }
            }
            .navigationTitle(l("Preview", "预览")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton() } }
        }
    }
}
