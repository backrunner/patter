import AppKit
import SwiftUI

struct ModelManagementView: View {
    @ObservedObject var library: ModelLibrary
    let running: Bool
    @State private var repository = ""
    @State private var inspecting = false
    @State private var accessToken = ""
    @State private var deletion: ModelPreset?
    @State private var cleanupSelection: CleanupConfirmation?
    @State private var inspected: ModelPreset?
    @State private var details: DetailsContext?

    private struct DetailsContext: Identifiable {
        let model: ModelPreset
        let group: ModelGroup
        var id: String { model.id }
    }

    private struct CleanupConfirmation: Identifiable {
        let id = UUID()
        let items: [ReclaimableModel]
        var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }
    }

    private static var machineMemoryGB: Int {
        max(8, Int((ProcessInfo.processInfo.physicalMemory / (1024 * 1024 * 1024))))
    }

    var body: some View {
        Form {
            if running {
                Section { RunningNotice(inset: false) }
            }
            ForEach(["asr", "mt", "diarization", "separation", "separation3", "voiceprint", "vad"], id: \.self) { kind in
                Section {
                    ForEach(library.groups(for: kind)) { group in
                        if group.hasMultipleQuantizations {
                            ModelGroupRow(
                                group: group,
                                library: library,
                                running: running,
                                accessToken: accessToken,
                                machineMemoryGB: Self.machineMemoryGB,
                                onDelete: { deletion = $0 },
                                onDetails: { details = DetailsContext(model: $0, group: group) }
                            )
                        } else if let model = group.variants.first {
                            singleModelRow(model, group: group)
                        }
                    }
                } header: {
                    HStack(spacing: 6) {
                        Text(title(kind))
                        if ["diarization", "separation", "separation3", "voiceprint", "vad"].contains(kind) {
                            Text(l("Optional", "可选")).foregroundStyle(.tertiary)
                        }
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
            storageSection
        }
        .formStyle(.grouped)
        .onAppear { library.refresh() }
        .sheet(item: $details) { context in
            detailsSheet(model: context.model, group: context.group)
        }
        .alert(item: $deletion) { model in
            Alert(
                title: Text(l("Delete model?", "删除模型？")),
                message: Text(model.name + " (" + ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file) + ")"),
                primaryButton: .destructive(Text(l("Delete", "删除"))) { library.remove(model.id); library.forget(model) },
                secondaryButton: .cancel()
            )
        }
        .alert(item: $cleanupSelection) { confirmation in
            let sizeText = ByteCountFormatter.string(fromByteCount: confirmation.totalBytes, countStyle: .file)
            let names = confirmation.items.map { "• \($0.displayName) (\(ByteCountFormatter.string(fromByteCount: $0.size, countStyle: .file)))" }
                .joined(separator: "\n")
            let title = confirmation.items.count == 1
                ? l("Remove unused model files?", "清理该未使用的模型文件？")
                : l("Clean up \(confirmation.items.count) unused model items?", "清理 \(confirmation.items.count) 项未使用的模型文件？")
            let message = l("This frees \(sizeText) on disk and does not affect your currently active models:\n\n\(names)",
                            "将释放约 \(sizeText) 磁盘空间，不会影响当前正在使用的模型：\n\n\(names)")
            return Alert(
                title: Text(title),
                message: Text(message),
                primaryButton: .destructive(Text(l("Delete Files", "清理文件"))) {
                    library.removeReclaimable(confirmation.items)
                },
                secondaryButton: .cancel()
            )
        }
        .confirmationDialog(
            l("Install model?", "安装模型？"),
            isPresented: Binding(get: { inspected != nil }, set: { if !$0 { inspected = nil } }),
            presenting: inspected
        ) { model in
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

    // MARK: - Single-Variant Row

    @ViewBuilder
    private func singleModelRow(_ model: ModelPreset, group: ModelGroup) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(model.name).lineLimit(2)
                    if let q = model.quantizationLabel {
                        StatusBadge(text: q, tint: .secondary)
                    }
                    if let badge = singleModelBadge(model) {
                        StatusBadge(text: badge.text, tint: badge.tint)
                    }
                    if library.installed.contains(model.id) && library.isSelected(model) {
                        StatusBadge(text: l("Selected", "已选用"))
                    }
                }
                Text(library.downloads[model.id] ?? singleModelSubtitle(model))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            controls(model)
            Button { details = DetailsContext(model: model, group: group) } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless).help(l("Model details", "模型详情"))
                .accessibilityLabel(l("Model details", "模型详情") + " · " + model.name)
        }
        .padding(.vertical, 2)
    }

    private func singleModelBadge(_ model: ModelPreset) -> (text: String, tint: Color)? {
        switch model.id {
        case "wespeaker-resnet34-lm":
            return (l("Multilingual · Recommended", "多语种推荐"), .teal)
        case "campplus-zh-en":
            return (l("ZH / EN", "中英专用"), .secondary)
        default:
            return nil
        }
    }

    private func singleModelSubtitle(_ model: ModelPreset) -> String {
        let base = subtitle(model)
        if model.isCohere {
            return base + " · " + l("14 languages · Verbatim or clean text · Word timing", "14 种语言 · 逐字或精简听写 · 逐词时间戳")
        }
        switch model.id {
        case "wespeaker-resnet34-lm":
            return base + " · " + l("256-dim multilingual voiceprint (FP16 Metal accelerated)", "256 维多语种声纹（FP16 Metal 加速）")
        case "campplus-zh-en":
            return base + " · " + l("192-dim Chinese/English voiceprint (FP16 Metal accelerated)", "192 维中英声纹（FP16 Metal 加速）")
        default:
            return base
        }
    }

    // MARK: - Storage & Cleanup Section

    private var storageSection: some View {
        let hasActiveDraft = library.presets.contains(where: { library.isActiveDraftMT($0) })
        let usedText = ByteCountFormatter.string(fromByteCount: library.totalDiskUsage, countStyle: .file)
        let folderDetail: String = {
            if let free = library.freeSpace {
                let freeText = ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
                return l("Used: \(usedText) · Available: \(freeText)", "已占用：\(usedText) · 可用空间：\(freeText)")
            }
            return l("Used: \(usedText)", "已占用：\(usedText)")
        }()

        return Section {
            LabeledContent {
                Button(l("Show in Finder", "在访达中显示")) {
                    try? FileManager.default.createDirectory(at: ModelLibrary.root, withIntermediateDirectories: true)
                    NSWorkspace.shared.activateFileViewerSelecting([ModelLibrary.root])
                }
            } label: {
                SettingsLabel(title: l("Models folder", "模型文件夹"), detail: folderDetail, icon: "internaldrive")
            }

            if library.reclaimable.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(.green)
                        .frame(width: 22)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l("Unused model files", "未使用的模型文件"))
                        Text(l("All downloaded model files are currently in use.", "已下载的模型文件当前均在使用中，暂无可清理项。"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        let reclaimText = ByteCountFormatter.string(fromByteCount: library.reclaimableBytes, countStyle: .file)
                        SettingsLabel(
                            title: l("Unused model files", "未使用的模型文件"),
                            detail: l("\(library.reclaimable.count) item(s) not in use · Reclaim \(reclaimText)",
                                      "\(library.reclaimable.count) 项未启用或已移除的模型文件 · 可释放 \(reclaimText)"),
                            icon: "trash.slash"
                        )
                        Spacer(minLength: 8)
                        Button(l("Clean Up All…", "一键清理…"), role: .destructive) {
                            cleanupSelection = CleanupConfirmation(items: library.reclaimable)
                        }
                        .disabled(running)
                    }

                    VStack(spacing: 6) {
                        ForEach(library.reclaimable) { item in
                            HStack(spacing: 8) {
                                Text(item.displayName)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                reclaimableBadge(item)
                                Spacer(minLength: 8)
                                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                    .font(.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                Button {
                                    cleanupSelection = CleanupConfirmation(items: [item])
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .disabled(running)
                                .help(l("Delete files", "清理此模型文件"))
                                .accessibilityLabel(l("Delete", "清理") + " · " + item.displayName)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(l("Storage & Cleanup", "存储与空间清理"))
        } footer: {
            if hasActiveDraft {
                SettingsFooter(l(
                    "Hy-MT3-1.8B (4-bit) is actively paired as the live draft translator alongside your primary model on this \(Self.machineMemoryGB) GB Mac and is excluded from cleanup. You can still delete it individually above if you prefer.",
                    "Hy-MT3-1.8B（4-bit）当前正作为 \(Self.machineMemoryGB) GB 内存机型的实时草稿翻译器与主模型协同工作，因此未计入未使用列表；如需释放空间，仍可在上方单独删除。"
                ))
            }
        }
    }

    @ViewBuilder
    private func reclaimableBadge(_ item: ReclaimableModel) -> some View {
        switch item.kind {
        case .obsoleteFolder:
            StatusBadge(text: l("Removed Model", "已移除旧模型"), tint: .orange)
        case .stalePartial:
            StatusBadge(text: l("Stale Cache", "残留缓存"), tint: .orange)
        case .unusedInstalled:
            StatusBadge(text: l("Not Selected", "未选用"), tint: .secondary)
        }
    }

    // MARK: - Details Sheet

    private func detailsSheet(model: ModelPreset, group: ModelGroup) -> some View {
        let memText = ByteCountFormatter.string(fromByteCount: model.estimatedMemoryBytes, countStyle: .file)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(model.name).font(.title3.weight(.semibold)).textSelection(.enabled)
                if let q = model.quantizationLabel {
                    StatusBadge(text: q, tint: .accentColor)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow { Text(l("Task", "用途")).foregroundStyle(.secondary); Text(title(model.kind)) }
                GridRow { Text(l("Download size", "下载大小")).foregroundStyle(.secondary); Text(ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file)) }
                if model.kind == "asr" || model.kind == "mt" {
                    GridRow { Text(l("Est. memory", "预估内存")).foregroundStyle(.secondary); Text("~" + memText) }
                }
                GridRow { Text(l("Revision", "版本")).foregroundStyle(.secondary); Text(model.revision).font(.caption.monospaced()).textSelection(.enabled) }
                if let license = model.license, !license.isEmpty {
                    GridRow { Text(l("License", "许可证")).foregroundStyle(.secondary); Text(license).textSelection(.enabled) }
                }
            }
            if group.hasMultipleQuantizations {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text(l("Quantization variants", "量化版本对比")).font(.subheadline.weight(.semibold))
                    ForEach(group.variants) { variant in
                        HStack(spacing: 8) {
                            Text(variant.quantizationLabel ?? variant.name).font(.callout.weight(.medium)).frame(width: 52, alignment: .leading)
                            Text(ByteCountFormatter.string(fromByteCount: variant.size, countStyle: .file))
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 68, alignment: .leading)
                            Text(ModelGroupRow.shortTradeoff(for: variant))
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if library.isSelected(variant) {
                                StatusBadge(text: l("In Use", "已选用"), tint: .green)
                            } else if library.isActiveDraftMT(variant) {
                                StatusBadge(text: l("Live Draft", "草稿中"), tint: .blue)
                            } else if library.installed.contains(variant.id) {
                                StatusBadge(text: l("Installed", "已下载"), tint: .secondary)
                            }
                        }
                    }
                }
            }
            if HubModels.isHYMT(model) {
                Text(HubModels.hyMTLanguageNote).font(.callout).foregroundStyle(.secondary)
                Text(HubModels.hyMTTerms).font(.callout).foregroundStyle(.secondary)
                Link(l("Read the upstream license", "查看原始许可"), destination: HubModels.hyMTLicense)
            } else if model.license?.lowercased().contains("gemma") == true || HubModels.isTranslateGemma(model) {
                Link(l("Read the Google Gemma Terms of Use", "查看 Google Gemma 使用条款"), destination: HubModels.gemmaTermsURL)
            }
            let canLocalQuantize = ["asr", "mt"].contains(model.kind) && !model.isCohere
                && (model.quantizationBits == nil || (model.quantizationBits ?? 16) >= 16)
                && library.installed.contains(model.id)
                && !group.variants.contains(where: { $0.quantizationBits == 4 && library.installed.contains($0.id) })
            if canLocalQuantize || library.downloads[model.id] != nil {
                Divider()
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l("On-device MLX quantization", "本机 MLX 量化转换"))
                            .font(.subheadline.weight(.semibold))
                        Text(l(
                            "Convert this unquantized model locally into a 4-bit MLX variant (~3.5× less unified memory) while keeping the original checkpoint.",
                            "在本机将该原版权重直接转换为 4-bit MLX 量化版（内存占用降低约 3.5 倍），原版模型文件会保留不受影响。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if let status = library.downloads[model.id] {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Button(l("Quantize to 4-bit", "本地转为 4-bit")) {
                            library.quantizeInstalled(model, bits: 4)
                        }
                        .disabled(running)
                    }
                }
            }
            HStack {
                if let repository = model.hubRepository,
                   let page = URL(string: "https://huggingface.co/" + repository + "/tree/" + model.revision) {
                    Link(l("View model on Hugging Face", "在 Hugging Face 查看模型"), destination: page)
                }
                Spacer()
                Button(l("Done", "完成")) { details = nil }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(minWidth: 460)
    }

    // MARK: - Single-Row Controls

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
        case "voiceprint": return l("Speaker voiceprint refinement", "声纹说话人精分")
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
        case "asr": return l(
            "Turns speech into text. Required for captions. Choose Qwen3-ASR (30 languages), Cohere Transcribe 2 (14 languages), Voxtral Realtime (native streaming, 13 langs), or Microsoft VibeVoice-ASR (large streaming / 50+ langs) based on your Mac's memory.",
            "把语音转成文字，字幕必需。可按需求与设备内存选择 Qwen3-ASR（30 语种）、Cohere Transcribe 2（14 语种）、Voxtral Realtime（原生流式 13 语种）或微软 VibeVoice-ASR（流式/50+ 语种大模型）。"
        )
        case "mt": return l(
            "Translates captions and screen text. Dedicated translators HY-MT3 (102 languages) and Google TranslateGemma-4B-IT (55+ languages) are recommended; Qwen3 is available as a general alternative. Choose 4-bit for best speed/memory balance, or 8-bit for near-BF16 accuracy on 24 GB+ Macs. Not needed for Original only.",
            "翻译字幕和屏幕文字。优先推荐专为翻译优化的 HY-MT3 系列（102 种语言）与 Google TranslateGemma-4B-IT（55+ 种语言），亦可按需选用 Qwen3 通用模型。常规首选 4-bit（速度与内存最均衡）；24 GB 以上内存追求近无损精度可选 8-bit。选择「仅原文」时无需下载。"
        )
        case "vad": return l("Filters out music and noise so they aren't transcribed as speech.", "过滤音乐和噪声，避免被误写成字幕。")
        case "separation": return l("Automatically separates simultaneous speakers at 16 kHz whenever Speaker identification detects overlap (zero cost on non-overlapping speech).", "配合「说话人区分」使用：检测到多人同时发言时自动启用 16 kHz 语音分离，单人轮流发言时零开销。")
        case "separation3": return l("Lazily separates 3–4 simultaneous speakers when more than two people speak at the exact same instant (zero cost for 1–2 speakers).", "仅在检测到 3–4 人完全同时重叠发言时按需加载分离，1–2 人场景零开销。")
        case "voiceprint": return l("FP16 Metal-accelerated voiceprint encoders that split merged same-gender speakers and track unlimited speakers across long sessions. Choose WeSpeaker for multilingual switching or CAM++ for compact Chinese/English.", "基于 MLX FP16 加速的轻量声纹模型：自动拆分被合并的同性说话人，突破 4 人上限并保持长会议编号稳定。多语种切换推荐 WeSpeaker，中英轻量场景可选 CAM++。")
        default: return l("Tells up to four speakers apart and marks overlapping speech.", "区分最多四位说话人，并标记多人同时发言。")
        }
    }

    private func subtitle(_ model: ModelPreset) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file)
        return (model.repository.map { $0 + " · " + model.revision.prefix(8) + " · " } ?? "") + bytes
    }
}

// MARK: - Grouped Multi-Quantization Row

private struct ModelGroupRow: View {
    let group: ModelGroup
    @ObservedObject var library: ModelLibrary
    let running: Bool
    let accessToken: String
    let machineMemoryGB: Int
    let onDelete: (ModelPreset) -> Void
    let onDetails: (ModelPreset) -> Void

    @State private var focusedID: String?

    private var focused: ModelPreset {
        if let focusedID, let match = group.variants.first(where: { $0.id == focusedID }) {
            return match
        }
        return defaultVariant
    }

    private var recommendedVariantID: String? {
        ModelHardwareAdvisor.recommendedVariantID(in: group.variants, machineMemoryGB: machineMemoryGB)
    }

    private var defaultVariant: ModelPreset {
        if let selected = group.variants.first(where: { library.installed.contains($0.id) && library.isSelected($0) }) {
            return selected
        }
        if let draft = group.variants.first(where: { library.isActiveDraftMT($0) }) {
            return draft
        }
        if let activeTransfer = group.variants.first(where: { library.downloads[$0.id] != nil || library.paused.contains($0.id) }) {
            return activeTransfer
        }
        if let installed = group.variants.first(where: { library.installed.contains($0.id) }) {
            return installed
        }
        if let recID = recommendedVariantID, let rec = group.variants.first(where: { $0.id == recID }) {
            return rec
        }
        return group.variants[0]
    }

    private var selectedInGroup: ModelPreset? {
        group.variants.first(where: { library.installed.contains($0.id) && library.isSelected($0) })
    }

    private var activeDraftInGroup: ModelPreset? {
        group.variants.first(where: { library.isActiveDraftMT($0) })
    }

    var body: some View {
        let current = focused
        VStack(alignment: .leading, spacing: 10) {
            // 1. Model family header & badges
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(group.title)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                familyRoleBadge
                if let active = selectedInGroup {
                    let q = active.quantizationLabel ?? ""
                    StatusBadge(
                        text: q.isEmpty ? l("Selected", "已选用") : l("In Use · \(q)", "已选用 · \(q)"),
                        tint: .green
                    )
                } else if let draft = activeDraftInGroup {
                    let q = draft.quantizationLabel ?? ""
                    StatusBadge(
                        text: q.isEmpty ? l("Live Draft", "草稿加速中") : l("Live Draft · \(q)", "草稿加速中 · \(q)"),
                        tint: .blue
                    )
                }
                Spacer(minLength: 6)
                Button { onDetails(current) } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.borderless)
                    .help(l("Model details", "模型详情"))
                    .accessibilityLabel(l("Model details", "模型详情") + " · " + current.name)
            }

            if let summary = familySummary {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 2. Quantization variant selector cards
            HStack(spacing: 8) {
                ForEach(group.variants) { variant in
                    variantCard(variant, isFocused: variant.id == current.id)
                }
            }

            // 3. Hardware-aware guidance & actions for the focused quantization
            HStack(alignment: .center, spacing: 10) {
                guidanceLabel(for: current)
                Spacer(minLength: 8)
                variantControls(for: current)
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func variantCard(_ variant: ModelPreset, isFocused: Bool) -> some View {
        let q = variant.quantizationLabel ?? variant.name
        let sizeText = ByteCountFormatter.string(fromByteCount: variant.size, countStyle: .file)
        let isInstalled = library.installed.contains(variant.id)
        let isSelected = isInstalled && library.isSelected(variant)
        let isDraft = library.isActiveDraftMT(variant)
        let isDownloading = library.downloads[variant.id] != nil
        let isPaused = library.paused.contains(variant.id)
        let isRecommended = variant.id == recommendedVariantID

        Button {
            focusedID = variant.id
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(q)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    if isSelected {
                        Label(l("In Use", "已选用"), systemImage: "checkmark.circle.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.green)
                    } else if isDraft {
                        Label(l("Draft", "草稿中"), systemImage: "bolt.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.blue)
                    } else if isDownloading {
                        ProgressView().controlSize(.mini)
                    } else if isPaused {
                        Label(l("Paused", "已暂停"), systemImage: "pause.circle.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    } else if isInstalled {
                        Label(l("Installed", "已下载"), systemImage: "checkmark.circle")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                    } else if isRecommended {
                        Text(l("Recommended", "推荐"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.teal.opacity(0.14), in: Capsule())
                    }
                }
                Text("\(sizeText) · \(Self.shortTradeoff(for: variant))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isFocused ? Color.accentColor.opacity(0.09) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.accentColor : Color.primary.opacity(0.10),
                        lineWidth: isFocused ? 1.5 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(group.title) \(q), \(sizeText)")
        .accessibilityAddTraits(isFocused ? .isSelected : [])
    }

    @ViewBuilder
    private func guidanceLabel(for variant: ModelPreset) -> some View {
        if let progress = library.downloads[variant.id] {
            Text(progress)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        } else {
            let (text, warning) = guidanceMessage(for: variant)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if warning {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                Text(text)
                    .font(.caption)
                    .foregroundStyle(warning ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func variantControls(for variant: ModelPreset) -> some View {
        let q = variant.quantizationLabel ?? ""
        let suffix = q.isEmpty ? "" : " " + q
        if library.downloads[variant.id] != nil {
            ProgressView().controlSize(.small)
            Button(l("Pause", "暂停")) { library.pause(variant.id) }
        } else if library.paused.contains(variant.id) {
            Button(l("Resume", "继续下载")) { library.download(variant, token: variant.repository != nil ? accessToken : "") }
            Button(l("Cancel", "取消")) { library.cancel(variant.id) }
        } else if library.installed.contains(variant.id) {
            if !library.isSelected(variant) {
                Button(l("Use\(suffix)", "选用\(suffix)")) { library.select(variant) }
                    .disabled(running)
            }
            Button { onDelete(variant) } label: { Image(systemName: "trash") }
                .disabled(running)
                .buttonStyle(.borderless)
                .help(l("Delete \(variant.name)", "删除 \(variant.name)"))
                .accessibilityLabel(l("Delete model", "删除模型") + " · " + variant.name)
        } else {
            Button(l("Download\(suffix)", "下载\(suffix)")) {
                library.download(variant, token: variant.repository != nil ? accessToken : "")
            }
            .controlSize(.regular)
        }
    }

    @ViewBuilder
    private var familyRoleBadge: some View {
        switch group.id {
        case "hy-mt3-18b":
            StatusBadge(text: l("Recommended · Translation", "首选推荐 · 专用翻译"), tint: .teal)
        case "hy-mt3-7b":
            StatusBadge(text: l("High Accuracy · Translation", "高精度 · 专用翻译"), tint: .indigo)
        case "translategemma-4b-it":
            StatusBadge(text: l("Google · Dedicated MT", "Google · 专用翻译"), tint: .blue)
        case "qwen3-17b", "qwen3-4b-instruct-2507":
            StatusBadge(text: l("Qwen3 General", "Qwen3 通用"), tint: .secondary)
        case "qwen3-asr-17b":
            StatusBadge(text: l("High Accuracy", "高精度推荐"), tint: .indigo)
        case "qwen3-asr-06b":
            StatusBadge(text: l("Lightweight · Fast", "轻量极速"), tint: .teal)
        case "voxtral-mini-4b-realtime":
            StatusBadge(text: l("Realtime · 13 Langs", "原生流式 · 13 语种"), tint: .blue)
        case "vibevoice-asr-streaming-7b":
            StatusBadge(text: l("Microsoft · Streaming", "微软 · 流式大模型"), tint: .purple)
        case "vibevoice-asr":
            StatusBadge(text: l("Microsoft · 50+ Langs", "微软 · 50+ 语种"), tint: .purple)
        default:
            EmptyView()
        }
    }

    private var familySummary: String? {
        switch group.id {
        case "hy-mt3-18b":
            return l(
                "Dedicated 102-language translator with ultra-low latency; auto-accelerates live drafts alongside 7B on 24 GB+ Macs.",
                "专为翻译优化（102 种语言），首字延迟极低；24 GB 以上内存机型使用 7B 时自动充当实时草稿加速。"
            )
        case "hy-mt3-7b":
            return l(
                "Flagship 102-language dedicated translator with superior accuracy for long sentences and technical terms.",
                "旗舰级专用翻译模型（102 种语言），长难句、专有名词与上下文语境更准确。"
            )
        case "translategemma-4b-it":
            return l(
                "Google's RL-tuned dedicated translator built on Gemma 3 (55 core + 160+ template languages) — sweet-spot 4B accuracy (~2.4 GB in 4-bit) with fused MLX acceleration.",
                "Google 基于 Gemma 3 强化学习微调的专用翻译模型（55 种核心精调语种），4B 黄金体积（4-bit 约占 2.4 GB 内存）兼顾长难句自然度与 MLX 融合极速推理。"
            )
        case "qwen3-17b":
            return l(
                "Compact Qwen3 general-purpose fallback when you prefer a general model outside HY-MT3.",
                "轻量级 Qwen3 通用模型，作为 HY-MT3 之外的通用备选。"
            )
        case "qwen3-4b-instruct-2507":
            return l(
                "Mid-sized Qwen3 general instruct model with strong comprehension for general-domain text.",
                "中尺寸 Qwen3 通用指令模型，通用语义理解较强。"
            )
        case "qwen3-asr-06b":
            return l(
                "Fast, lightweight speech recognition with low memory usage — ideal for 8–16 GB Macs.",
                "轻量快速语音识别，内存占用低，适合 8–16 GB 内存设备或追求极低资源占用。"
            )
        case "qwen3-asr-17b":
            return l(
                "Higher-accuracy multilingual speech recognition — stronger on accents, mixed languages, and noise.",
                "高精度多语种语音识别，对口音、中英混说及嘈杂环境更稳健。"
            )
        case "voxtral-mini-4b-realtime":
            return l(
                "Mistral 4B native O(1) streaming ASR (13 languages, Apache-2.0) — incremental live decoding with 4-bit or unquantized FP16.",
                "Mistral 4B 原生增量流式听写（13 种语种，Apache-2.0），实时增量解码不重复计算前文，可选 4-bit 量化或 FP16 原版。"
            )
        case "vibevoice-asr-streaming-7b":
            return l(
                "Microsoft 7B streaming ASR (10 major languages, MIT) accelerated with fused MLX Qwen2 — choose 4-bit quantized or unquantized BF16 by device RAM.",
                "微软 7B 流式语音大模型（中英日韩法德西意葡俄 10 语种，MIT），已适配 MLX 算子融合加速；按设备内存可选 4-bit 量化或 BF16 不量化原版。"
            )
        case "vibevoice-asr":
            return l(
                "Microsoft VibeVoice 50+ language long-form ASR (MIT) with fused MLX acceleration & offline tokenizer — choose 4-bit, 8-bit, or unquantized BF16.",
                "微软 VibeVoice 50+ 语种长上下文语音大模型（MIT），已适配 MLX 融合加速与离线分词器；按设备内存可选 4-bit、8-bit 或 BF16 不量化原版。"
            )
        default:
            return nil
        }
    }

    static func shortTradeoff(for variant: ModelPreset) -> String {
        switch variant.quantizationBits {
        case 4: return l("Faster · Less RAM", "速度快 · 省内存")
        case 6: return l("Balanced precision", "均衡精度")
        case 8: return l("Near-lossless", "更高精度 · 近无损")
        case 16: return l("Unquantized · Full precision", "不量化 · 原版精度")
        default: return l("Standard precision", "标准精度")
        }
    }

    private func guidanceMessage(for variant: ModelPreset) -> (String, Bool) {
        ModelHardwareAdvisor.guidance(
            for: variant,
            machineMemoryGB: machineMemoryGB,
            isActiveDraftMT: library.isActiveDraftMT(variant),
            hasFourBitAlternative: group.variants.contains(where: { $0.quantizationBits == 4 })
        )
    }
}

enum ModelHardwareAdvisor {
    static func recommendedVariantID(in variants: [ModelPreset], machineMemoryGB: Int) -> String? {
        if machineMemoryGB >= 64,
           let unquantized = variants.first(where: { $0.quantizationBits == 16 }),
           Double(unquantized.estimatedMemoryBytes) / 1_000_000_000.0 <= Double(machineMemoryGB) * 0.35 {
            return unquantized.id
        }
        if machineMemoryGB >= 32,
           let eightBit = variants.first(where: { $0.quantizationBits == 8 }),
           Double(eightBit.estimatedMemoryBytes) / 1_000_000_000.0 <= Double(machineMemoryGB) * 0.32,
           eightBit.familyKey == "vibevoice-asr" {
            return eightBit.id
        }
        if let fourBit = variants.first(where: { $0.quantizationBits == 4 }) {
            return fourBit.id
        }
        return variants.first?.id
    }

    static func guidance(
        for variant: ModelPreset,
        machineMemoryGB: Int,
        isActiveDraftMT: Bool = false,
        hasFourBitAlternative: Bool = true
    ) -> (String, Bool) {
        let memGB = Double(variant.estimatedMemoryBytes) / 1_000_000_000.0
        let memLabel = String(format: "%.1f GB", memGB)
        let ratio = memGB / Double(max(8, machineMemoryGB))
        let isTightOnMemory = ratio > 0.45

        if isActiveDraftMT {
            return (
                l("Active as live draft translator (~\(memLabel) RAM) alongside your primary model.",
                  "当前正与主翻译模型协同提供毫秒级实时草稿（约占 \(memLabel) 内存）。"),
                false
            )
        }

        if variant.quantizationBits == 16 {
            if ratio > 0.55 {
                let advice = hasFourBitAlternative
                    ? l("choose 4-bit (or 8-bit) on this \(machineMemoryGB) GB Mac for smooth live captions.",
                        "本机为 \(machineMemoryGB) GB 内存，建议选用 4-bit（或 8-bit）量化版以保持流畅。")
                    : l("this \(machineMemoryGB) GB Mac may swap under load.",
                        "本机为 \(machineMemoryGB) GB 内存，运行时可能触发内存交换。")
                return (
                    l("Unquantized full precision needs ~\(memLabel) unified memory — \(advice)",
                      "不量化原版约需 \(memLabel) 统一内存；\(advice)"),
                    true
                )
            }
            if ratio > 0.42 {
                return (
                    l("Unquantized full precision (~\(memLabel) RAM) fits on this \(machineMemoryGB) GB Mac; prefer 4-bit/8-bit if pairing with a 7B translator.",
                      "不量化原版（约需 \(memLabel) 内存）可在本机 \(machineMemoryGB) GB 内存下运行；如同时启用 7B 翻译模型，建议优先选 4-bit/8-bit。"),
                    false
                )
            }
            return (
                l("Unquantized full precision with MLX fused acceleration (~\(memLabel) RAM) — plenty of headroom on this \(machineMemoryGB) GB Mac.",
                  "不量化原版精度 + MLX 融合加速（约需 \(memLabel) 内存），本机 \(machineMemoryGB) GB 内存充裕，可流畅运行。"),
                false
            )
        }

        if variant.quantizationBits == 8 {
            if isTightOnMemory {
                return (
                    l("Needs ~\(memLabel) unified memory. On this \(machineMemoryGB) GB Mac, 4-bit is recommended for smooth live captions.",
                      "约需 \(memLabel) 统一内存；本机为 \(machineMemoryGB) GB 内存，建议优先选 4-bit 以保持流畅。"),
                    true
                )
            }
            if variant.id == "hy-mt3-7b-8bit" {
                return (
                    l("Near-BF16 parity (chrF++ 43.75, ~\(memLabel) RAM). Your \(machineMemoryGB) GB Mac has plenty of headroom.",
                      "接近原版 BF16 精度（chrF++ 43.75，约需 \(memLabel) 内存），本机 \(machineMemoryGB) GB 内存充裕。"),
                    false
                )
            }
            return (
                l("Near-lossless 8-bit quantization (~\(memLabel) RAM). Great fit for your \(machineMemoryGB) GB Mac when prioritizing accuracy.",
                  "近无损 8-bit 量化（约需 \(memLabel) 内存），适合本机 \(machineMemoryGB) GB 内存下兼顾高精度与速度。"),
                false
            )
        }

        if variant.quantizationBits == 4 {
            if ratio > 0.55 {
                return (
                    l("Needs ~\(memLabel) unified memory, which is tight on an \(machineMemoryGB) GB Mac. Consider Qwen3-ASR-0.6B/1.7B for lighter live captions.",
                      "约需 \(memLabel) 统一内存，在 \(machineMemoryGB) GB 内存机型上偏紧；建议优先考虑更轻量的 Qwen3-ASR-0.6B/1.7B。"),
                    true
                )
            }
            if variant.id == "hy-mt3-7b-4bit" {
                return (
                    l("Recommended · Quality near 8-bit (chrF++ 43.69) at nearly 2× speed and ~\(memLabel) RAM.",
                      "推荐选择 · 译质接近 8-bit（chrF++ 43.69），速度近 2 倍，约需 \(memLabel) 内存。"),
                    false
                )
            }
            return (
                l("MLX 4-bit quantized · Fastest decoding with ~\(memLabel) RAM — best balance for live captions.",
                  "MLX 4-bit 量化 · 解码速度最快（约需 \(memLabel) 内存），实时字幕体验最均衡。"),
                false
            )
        }

        return (l("Estimated memory: ~\(memLabel).", "预估内存占用约 \(memLabel)。"), false)
    }
}
