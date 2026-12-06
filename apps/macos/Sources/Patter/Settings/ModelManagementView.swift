import AppKit
import SwiftUI

struct ModelManagementView: View {
    @ObservedObject var library: ModelLibrary
    let running: Bool
    @State private var repository = ""
    @State private var inspecting = false
    @State private var accessToken = ""
    @State private var deletion: ModelPreset?
    @State private var inspected: ModelPreset?
    @State private var details: ModelPreset?

    var body: some View {
        Form {
            if running {
                Section { RunningNotice(inset: false) }
            }
            ForEach(["asr", "mt", "diarization", "separation", "separation3", "voiceprint", "vad"], id: \.self) { kind in
                Section {
                    ForEach(library.presets.filter { $0.kind == kind }) { model in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(model.name).lineLimit(2)
                                    if model.id == "hy-mt3-18b-4bit" {
                                        StatusBadge(text: l("Fast", "极速推荐"), tint: .blue)
                                    } else if model.id == "qwen3-asr-17b" || model.id == "hy-mt3-7b-4bit" {
                                        StatusBadge(text: l("High Accuracy", "高精度推荐"), tint: .indigo)
                                    }
                                    if library.installed.contains(model.id) && library.isSelected(model) {
                                        StatusBadge(text: l("Selected", "已选用"))
                                    }
                                }
                                Text(library.downloads[model.id] ?? subtitle(model))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            controls(model)
                            Button { details = model } label: { Image(systemName: "info.circle") }
                                .buttonStyle(.borderless).help(l("Model details", "模型详情"))
                                .accessibilityLabel(l("Model details", "模型详情") + " · " + model.name)
                        }
                        .padding(.vertical, 2)
                    }
                } header: {
                    HStack(spacing: 6) {
                        Text(title(kind))
                        if ["diarization", "separation", "separation3", "voiceprint", "vad"].contains(kind) { Text(l("Optional", "可选")).foregroundStyle(.tertiary) }
                    }
                } footer: { SettingsFooter(purpose(kind)) }
            }
            Section {
                HStack {
                    TextField(text: $repository, prompt: Text(verbatim: "owner/model")) { Text(l("Repository", "仓库")) }
                        .onSubmit(check)
                    if inspecting { ProgressView().controlSize(.small) }
                    Button(l("Check Model", "检查模型"), action: check)
                        .disabled(inspecting || repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                DisclosureGroup(l("Private or gated repositories", "私有或受限仓库")) {
                    SecureField(l("Hugging Face read token", "Hugging Face 读取令牌"), text: $accessToken)
                    Text(l("Use a token with read access. It stays in memory for this download.", "请使用具有读取权限的令牌。令牌仅在本次操作中保留于内存。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } header: { Text(l("Add from Hugging Face", "从 Hugging Face 添加")) }
              footer: { SettingsFooter(l("Accepts owner/model, owner/model@revision, or a model page link.", "支持 owner/model、owner/model@revision 或模型页链接。")) }
            if let error = library.error {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).textSelection(.enabled) }
            }
            Section(l("Storage", "存储")) {
                LabeledContent {
                    Button(l("Show in Finder", "在访达中显示")) {
                        try? FileManager.default.createDirectory(at: ModelLibrary.root, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([ModelLibrary.root])
                    }
                } label: {
                    SettingsLabel(title: l("Models folder", "模型文件夹"),
                                  detail: library.freeSpace.map { l("Available: ", "可用空间：") + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) },
                                  icon: "internaldrive")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { library.refresh() }
        .sheet(item: $details) { model in
            VStack(alignment: .leading, spacing: 14) {
                Text(model.name).font(.title3.weight(.semibold)).textSelection(.enabled)
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                    GridRow { Text(l("Task", "用途")).foregroundStyle(.secondary); Text(title(model.kind)) }
                    GridRow { Text(l("Download size", "下载大小")).foregroundStyle(.secondary); Text(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file)) }
                    GridRow { Text(l("Revision", "版本")).foregroundStyle(.secondary); Text(model.revision).font(.caption.monospaced()).textSelection(.enabled) }
                    if let license = model.license, !license.isEmpty {
                        GridRow { Text(l("License", "许可证")).foregroundStyle(.secondary); Text(license).textSelection(.enabled) }
                    }
                }
                if HubModels.isHYMT(model) {
                    Text(HubModels.hyMTLanguageNote).font(.callout).foregroundStyle(.secondary)
                    Text(HubModels.hyMTTerms).font(.callout).foregroundStyle(.secondary)
                    Link(l("Read the upstream license", "查看原始许可"), destination: HubModels.hyMTLicense)
                }
                HStack {
                    if let repository = model.hubRepository,
                       let page = URL(string: "https://huggingface.co/" + repository + "/tree/" + model.revision) {
                        Link(l("View model on Hugging Face", "在 Hugging Face 查看模型"), destination: page)
                    }
                    Spacer()
                    Button(l("Done", "完成")) { details = nil }.keyboardShortcut(.defaultAction)
                }
            }.padding(22).frame(minWidth: 420)
        }
        .alert(item: $deletion) { model in
            Alert(title: Text(l("Delete model?", "删除模型？")), message: Text(model.name),
                  primaryButton: .destructive(Text(l("Delete", "删除"))) { library.remove(model.id); library.forget(model) },
                  secondaryButton: .cancel())
        }
        .confirmationDialog(l("Install model?", "安装模型？"), isPresented: Binding(get: { inspected != nil }, set: { if !$0 { inspected = nil } }), presenting: inspected) { model in
            if !library.installed.contains(model.id) {
                Button(l("Download", "下载")) { library.download(model, token: accessToken) }
            }
            if HubModels.isHYMT(model) {
                Button(l("Read the upstream license", "查看原始许可")) { NSWorkspace.shared.open(HubModels.hyMTLicense) }
            }
            Button(l("Close", "关闭"), role: .cancel) {}
        } message: { model in
            Text([model.name + " · " + title(model.kind) + " · " + subtitle(model),
                  HubModels.isHYMT(model) ? HubModels.hyMTTerms : nil].compactMap { $0 }.joined(separator: "\n\n"))
        }
    }

    @ViewBuilder private func controls(_ model: ModelPreset) -> some View {
        if library.downloads[model.id] != nil {
            ProgressView().controlSize(.small)
            Button(l("Pause", "暂停")) { library.pause(model.id) }
        } else if library.paused.contains(model.id) {
            Button(l("Resume", "继续下载")) { library.download(model, token: model.repository != nil ? accessToken : "") }
            Button(l("Cancel", "取消")) { library.cancel(model.id) }
        } else if library.installed.contains(model.id) {
            if library.isSelected(model) {
                if ["diarization", "separation", "separation3", "voiceprint", "vad"].contains(model.kind) {
                    Button(l("Turn Off", "停用")) { library.disableOptionalModel(model.kind) }.disabled(running)
                }
            } else {
                Button(l("Use", "选用")) { library.select(model) }.disabled(running)
            }
            Button { deletion = model } label: { Image(systemName: "trash") }.disabled(running)
                .buttonStyle(.borderless).help(l("Delete model", "删除模型"))
                .accessibilityLabel(l("Delete model", "删除模型") + " · " + model.name)
        } else {
            Button(l("Download", "下载")) { library.download(model, token: model.repository != nil ? accessToken : "") }
            if model.repository != nil {
                Button { deletion = model } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help(l("Remove from library", "从模型库移除"))
                    .accessibilityLabel(l("Remove from library", "从模型库移除") + " · " + model.name)
            }
        }
    }

    private func title(_ kind: String) -> String {
        switch kind {
        case "asr": return l("Transcription", "听写")
        case "mt": return l("Translation", "翻译")
        case "vad": return l("Speech detection", "语音检测")
        case "separation": return l("Overlapping speech separation (2-speaker)", "重叠语音分离（双人 16 kHz）")
        case "separation3": return l("Multi-speaker separation (3–4 speakers)", "多人同时叠声分离（3–4 人）")
        case "voiceprint": return l("Speaker voiceprint refinement", "声纹说话人精分 (CAM++)")
        default: return l("Speaker identification", "说话人区分")
        }
    }

    private func check() {
        guard !inspecting, !repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        inspecting = true
        Task {
            defer { inspecting = false }
            do {
                inspected = try await library.addRepository(repository, token: accessToken)
                library.error = nil
            } catch { library.error = error.localizedDescription }
        }
    }

    private func purpose(_ kind: String) -> String {
        switch kind {
        case "asr": return l("Turns speech into text. Required for captions.", "把语音转成文字，字幕必需。")
        case "mt": return l("Translates captions and screen text. Not needed for Original only.", "翻译字幕和屏幕文字。选择「仅原文」时无需下载。")
        case "vad": return l("Filters out music and noise so they aren't transcribed as speech.", "过滤音乐和噪声，避免被误写成字幕。")
        case "separation": return l("Automatically separates simultaneous speakers at 16 kHz whenever Speaker identification detects overlap (zero cost on non-overlapping speech).", "配合「说话人区分」使用：检测到多人同时发言时自动启用 16 kHz 语音分离，单人轮流发言时零开销。")
        case "separation3": return l("Lazily separates 3–4 simultaneous speakers when more than two people speak at the exact same instant (zero cost for 1–2 speakers).", "仅在检测到 3–4 人完全同时重叠发言时按需加载分离，1–2 人场景零开销。")
        case "voiceprint": return l("14 MB Chinese/English voiceprint encoder that splits merged same-gender speakers and tracks unlimited speakers persistently across long sessions.", "仅 14 MB 的中英声纹模型：自动拆分被合并的同性说话人，突破 4 人上限并保持长会议说话人编号稳定。")
        default: return l("Tells up to four speakers apart and marks overlapping speech.", "区分最多四位说话人，并标记多人同时发言。")
        }
    }

    private func subtitle(_ model: ModelPreset) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file)
        return (model.repository.map { $0 + " · " + model.revision.prefix(8) + " · " } ?? "") + bytes
    }
}
