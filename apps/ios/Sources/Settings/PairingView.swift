import SwiftUI
import VisionKit
import Vision
import AVFoundation

struct PairingView: View {
    @Environment(AppModel.self) private var app
    @Binding var draft: Preferences
    @State private var link = ""
    @State private var work: Task<Void, Never>?
    @State private var problem: String?
    @State private var confirm = false
    @State private var scan = false
    @State private var success = false

    private var preview: RemoteProfile? { (try? PairedMac.invitation(link))?.0 }
    var body: some View {
        Form {
            if let profile = preview {
                // Keep every part of the invitation visible before the user
                // makes a decision, even when replacing an existing pairing.
                Section {
                    LabeledContent(l("Host", "主机"), value: profile.baseURL.origin)
                    if let pin = TransferCode.fingerprint(in: link) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(l("Fingerprint", "指纹"))
                            Text(pin).font(.caption.monospaced()).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                    }
                    Button(action: pair) {
                        Label(draft.mac == nil ? l("Pair", "配对") : l("Replace pairing", "更换配对"),
                              systemImage: "link")
                            .frame(maxWidth: .infinity, minHeight: 40).contentShape(Rectangle())
                    }
                    .jadeButtonStyle().buttonBorderShape(.capsule)
                    .accessibilityIdentifier("mac.pair")
                    Button(l("Dismiss invitation", "取消邀请")) { link = ""; problem = nil }
                        .accessibilityIdentifier("mac.dismiss")
                } header: { Text(l("Pairing invitation", "配对邀请")) } footer: {
                    Text(l("Confirm the Mac address and fingerprint. Tap Done after connecting to save the pairing.",
                           "请核对 Mac 地址和指纹。连接成功后，点「完成」保存配对。"))
                }
            } else {
                if let mac = draft.mac {
                    Section(l("Paired Mac", "已配对的 Mac")) {
                        Label(mac.profile.name, systemImage: "desktopcomputer")
                        if !mac.profile.mtModel.isEmpty {
                            Toggle(l("Use for translation", "用于文字翻译"), isOn: Binding(
                                get: { draft.text == .mac }, set: { draft.text = $0 ? .mac : .apple }
                            ))
                        }
                        if !mac.profile.asrModel.isEmpty {
                            Toggle(l("Use for transcription", "用于语音识别"), isOn: Binding(
                                get: { draft.speech == .mac }, set: { draft.speech = $0 ? .mac : .apple }
                            ))
                        }
                        if success {
                            Label(l("Connection verified", "连接已验证"), systemImage: "checkmark.circle").foregroundStyle(Color.jadeText)
                        }
                        Button(l("Check connection", "检查连接"), systemImage: "network") { check(mac) }
                        Button(l("Disconnect", "取消配对"), role: .destructive) { confirm = true }
                    }
                }
                Section {
                    SecureField(l("Pairing link", "配对链接"), text: $link)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                        .accessibilityIdentifier("mac.link")
                    HStack {
                        PasteButton(payloadType: String.self) { lines in link = lines.first?.trimmed ?? "" }
                            .controlSize(.small).accessibilityIdentifier("mac.paste")
                        Spacer()
                        if QRScanner.supported {
                            Button(l("Scan QR code", "扫码"), systemImage: "qrcode.viewfinder") { scan = true }.buttonStyle(.borderless)
                        }
                    }
                    CodePhotoButton(problem: $problem) { link = $0 }
                    if !link.isEmpty {
                        Text(l("Paste a complete patter-pair link.", "请粘贴完整的 patter-pair 链接。")).font(.footnote).foregroundStyle(.secondary)
                    }
                } header: { Text(l("New pairing", "新配对")) }
                footer: {
                    Text(l("On the same network, enable sharing in Patter on your Mac and create a pairing link. Confirm the host before pairing.",
                           "连接同一网络，在 Mac 版 Patter 开启共享并生成配对链接。请核对主机后再配对。"))
                }
            }
            if let problem { Text(problem).foregroundStyle(.red).font(.footnote) }
        }
        .id(preview != nil)
        .disabled(work != nil)
        .overlay {
            if work != nil {
                HStack(spacing: 13) {
                    ProgressView()
                    Button(l("Cancel", "取消")) { cancel() }
                }.padding(20).glassSurface(in: Capsule())
            }
        }
        .onChange(of: link) { _, value in
            if !value.isEmpty { problem = nil; success = false }
        }
        .onChange(of: app.pendingPairing, initial: true) { _, value in
            if !value.isEmpty { cancel(); link = value; app.pendingPairing = "" }
        }
        .sheet(isPresented: $scan) { CodeScanSheet { link = $0 } }
        .confirmationDialog(l("Disconnect this Mac?", "取消配对这台 Mac？"), isPresented: $confirm, titleVisibility: .visible) {
            Button(l("Disconnect", "取消配对"), role: .destructive) { draft.unpair(); success = false }
        } message: {
            Text(l("Patter switches the affected engines to Apple. To revoke the token, also remove this device on your Mac.",
                   "相关引擎将切回 Apple。如需吊销凭据，请在 Mac 上移除此设备。"))
        }
        .onDisappear { cancel() }
    }

    private func cancel() { work?.cancel(); work = nil }
    private func pair() {
        problem = nil
        success = false
        let value = link
        work = Task {
            defer { if !Task.isCancelled { work = nil } }
            do {
                let mac = try await PairedMac.connect(value)
                try Task.checkCancellation()
                draft.mac = mac
                if !mac.profile.mtModel.isEmpty { draft.text = .mac }
                else if draft.text == .mac { draft.text = .apple }
                if !mac.profile.asrModel.isEmpty { draft.speech = .mac }
                else if draft.speech == .mac { draft.speech = .apple }
                link = ""
                success = true
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }

    private func check(_ mac: PairedMac) {
        problem = nil
        success = false
        work = Task {
            defer { if !Task.isCancelled { work = nil } }
            do {
                let models = try await mac.client().models()
                try Task.checkCancellation()
                guard (mac.profile.mtModel.isEmpty || models.contains(mac.profile.mtModel)) &&
                        (mac.profile.asrModel.isEmpty || models.contains(mac.profile.asrModel)) else {
                    throw PatterError(l("Sharing changed on your Mac. Use a new pairing link.", "Mac 的共享配置已更改，请使用新的配对链接。"))
                }
                success = true
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}

struct CodeScanSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var camera = false
    @State private var issue: String?
    let accept: (String) -> Void
    var body: some View {
        NavigationStack {
            Group {
                if let issue {
                    ContentUnavailableView(l("Camera unavailable", "相机不可用"), systemImage: "camera", description: Text(issue))
                } else if camera {
                    QRScanner(receive: { code in dismiss(); accept(code) }, failure: { issue = $0 })
                } else { ProgressView() }
            }
            .navigationTitle(l("Scan QR code", "扫描二维码")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton() } }
        }
        .task {
            if await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable { camera = true }
            else { issue = l("Allow camera access in Settings, or paste a code.", "请在系统设置中允许访问相机，或粘贴内容。") }
        }
    }
}

struct QRScanner: UIViewControllerRepresentable {
    let receive: (String) -> Void
    let failure: (String) -> Void
    static var supported: Bool { DataScannerViewController.isSupported }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                                recognizesMultipleItems: false, isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        Task { @MainActor in
            do { try scanner.startScanning() }
            catch { failure(error.localizedDescription) }
        }
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) { scanner.stopScanning() }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let owner: QRScanner
        private var handled = false
        init(_ owner: QRScanner) { self.owner = owner }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !handled, case let .barcode(code) = addedItems.first, let value = code.payloadStringValue else { return }
            handled = true
            scanner.stopScanning()
            owner.receive(value)
        }
        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            owner.failure(error.localizedDescription)
        }
    }
}
