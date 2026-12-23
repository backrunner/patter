import SwiftUI

/// Everything about one model that a choice doesn't depend on.
struct ModelDetailsSheet: View {
    let model: ModelPreset
    let group: ModelGroup
    @ObservedObject var library: ModelLibrary
    let running: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let memText = ByteCountFormatter.string(fromByteCount: model.estimatedMemoryBytes, countStyle: .file)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(model.name).font(.title3.weight(.semibold)).textSelection(.enabled)
                if let q = model.quantizationLabel {
                    StatusBadge(text: q, tint: .patterText)
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow { Text(l("Task", "用途")).foregroundStyle(.secondary); Text(ModelText.title(model.kind)) }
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
                    Text(l("Formats", "格式")).font(.subheadline.weight(.semibold))
                    ForEach(group.variants) { variant in
                        HStack(spacing: 8) {
                            Text(variant.quantizationLabel ?? variant.name).font(.callout.weight(.medium)).frame(width: 52, alignment: .leading)
                            Text(ByteCountFormatter.string(fromByteCount: variant.size, countStyle: .file))
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(width: 68, alignment: .leading)
                            Text(ModelText.tradeoff(variant))
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            if library.isSelected(variant) {
                                StatusBadge(text: l("In Use", "已选用"), tint: .patterText)
                            } else if library.isActiveDraftMT(variant) {
                                StatusBadge(text: l("Drafts captions", "生成字幕草稿"), tint: .patterText)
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
                Link(l("Read the upstream license", "查看原始许可"), destination: HubModels.hyMTLicense).foregroundStyle(.patterText)
            } else if model.license?.lowercased().contains("gemma") == true || HubModels.isTranslateGemma(model) {
                Link(l("Read the Google Gemma Terms of Use", "查看 Google Gemma 使用条款"), destination: HubModels.gemmaTermsURL).foregroundStyle(.patterText)
            }
            let canLocalQuantize = ["asr", "mt"].contains(model.kind) && !model.isCohere
                && (model.quantizationBits == nil || (model.quantizationBits ?? 16) >= 16)
                && library.installed.contains(model.id)
                && !group.variants.contains(where: { $0.quantizationBits == 4 && library.installed.contains($0.id) })
            if canLocalQuantize || library.downloads[model.id] != nil {
                Divider()
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l("Make a smaller copy", "生成更小的版本"))
                            .font(.subheadline.weight(.semibold))
                        Text(l(
                            "Convert this model to 4-bit on this Mac. It needs about 3.5 times less memory, and the original stays.",
                            "在本机转换为 4-bit，内存占用约减少 3.5 倍，原模型会保留。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if let status = library.downloads[model.id] {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(ModelText.progress(status)).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Button(l("Convert to 4-bit", "转换为 4-bit")) {
                            library.quantizeInstalled(model, bits: 4)
                        }
                        .disabled(running)
                    }
                }
            }
            HStack {
                if let repository = model.hubRepository,
                   let page = URL(string: "https://huggingface.co/" + repository + "/tree/" + model.revision) {
                    Link(l("View model on Hugging Face", "在 Hugging Face 查看模型"), destination: page).foregroundStyle(.patterText)
                }
                Spacer()
                Button(l("Done", "完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(minWidth: 460)
    }
}

/// Finds a model on Hugging Face and adds it to the list. Downloading it is the same step as for any other model.
struct AddModelSheet: View {
    @ObservedObject var library: ModelLibrary
    @Binding var token: String
    let onAdded: (ModelPreset) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var checking = false
    @State private var problem: String?
    @State private var needsToken = false
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l("Add from Hugging Face", "从 Hugging Face 添加")).font(.headline)
            Text(l("Paste a model page link or its name. Patter checks that it can run on this Mac before you download it.",
                   "粘贴模型页面链接或名称。Patter 会先检查它能否在本机运行，再由你决定是否下载。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("", text: $repository, prompt: Text(verbatim: "owner/model")).labelsHidden()
                .textFieldStyle(.roundedBorder).focused($focused).onSubmit(check).disabled(checking)
                .accessibilityLabel(l("Model link or name", "模型链接或名称"))
            Toggle(l("This model is private or needs approval", "此模型为私有或需要授权"), isOn: $needsToken)
            if needsToken {
                VStack(alignment: .leading, spacing: 4) {
                    SecureField("", text: $token, prompt: Text(l("Hugging Face read token", "Hugging Face 读取令牌"))).labelsHidden()
                        .textFieldStyle(.roundedBorder).accessibilityLabel(l("Hugging Face read token", "Hugging Face 读取令牌"))
                    Text(l("Kept only while Patter’s settings are open.", "仅在 Patter 设置打开期间保留。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            HStack {
                if checking { ProgressView().controlSize(.small); Text(l("Checking…", "正在检查…")).font(.callout).foregroundStyle(.secondary) }
                Spacer()
                Button(l("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l("Add", "添加"), action: check).glassButtonStyle(prominent: true).keyboardShortcut(.defaultAction)
                    .disabled(checking || repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20).frame(width: 420).tint(.patter)
        .onAppear { focused = true; needsToken = !token.isEmpty }
    }

    private func check() {
        guard !checking, !repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        checking = true; problem = nil
        Task {
            defer { checking = false }
            do {
                let model = try await library.addRepository(repository, token: needsToken ? token : "")
                onAdded(model); dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}
