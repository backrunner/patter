import SwiftUI
import UniformTypeIdentifiers

struct ModelsView: View {
    @Environment(AppModel.self) private var app
    @Binding var draft: Preferences
    @State private var importing: ModelPreset?
    @State private var deleting: ModelPreset?
    @State private var error: String?
    private var models: ModelLibrary { app.service.models }

    var body: some View {
        List {
            if let error = error ?? models.catalogError { Text(error).foregroundStyle(.red) }
            ForEach(models.presets) { model in
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(model.name).font(.headline)
                                Text(size(model) + "  ·  " + (model.license ?? model.kind))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            menu(model)
                        }
                        if let progress = models.progress[model.id] {
                            HStack {
                                ProgressView(value: min(max(progress, 0), 1))
                                Text(progress, format: .percent.precision(.fractionLength(0))).font(.caption.monospacedDigit())
                                Button(l("Pause", "暂停"), systemImage: "pause.fill") { models.pause(model.id) }
                                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                            }
                        } else if models.installed.contains(model.id) {
                            if active(model) {
                                Label(l("Selected", "已选用"), systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(Color.jadeText).font(.subheadline)
                            } else {
                                Button(l("Use model", "选用模型"), systemImage: "checkmark.circle") { activate(model) }
                                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
                            }
                        } else {
                            Button(models.paused.contains(model.id) ? l("Resume", "继续下载") : l("Download", "下载"),
                                   systemImage: "arrow.down.circle") { models.install(model) }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule)
                            .accessibilityIdentifier("model.download." + model.id)
                        }
                        if let failure = models.failures[model.id] {
                            Text(failure).font(.footnote).foregroundStyle(.red)
                        }
                    }.padding(.vertical, 6)
                } header: { Text(title(model)) }
                footer: {
                    if model.id == "asr" || model.id == ModelLibrary.mt {
                        Text(l("MLX runs on a physical device. Estimated working memory", "MLX 需要真机，预计工作内存")
                             + " " + ByteCountFormatter.string(fromByteCount: model.estimatedMemoryBytes, countStyle: .memory))
                    }
                }
            }
            Section {
                Text(l("Downloads come from pinned Hugging Face revisions. Import a folder containing the same files from Files. Patter checks every file before installation.",
                       "从 Hugging Face 固定版本下载，也可导入含相同文件的模型文件夹。安装前会逐个核对文件。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onAppear { models.refresh() }
        .fileImporter(isPresented: Binding(get: { importing != nil }, set: { _ in }), allowedContentTypes: [.folder],
                      allowsMultipleSelection: false, onCompletion: { result in
            defer { importing = nil }
            do {
                guard let model = importing, let url = try result.get().first else { return }
                models.install(model, folder: url)
            } catch { if (error as NSError).code != NSUserCancelledError { self.error = error.localizedDescription } }
        }, onCancellation: { importing = nil })
        .confirmationDialog(l("Delete model files?", "删除模型文件？"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { model in
            Button(l("Delete", "删除"), role: .destructive) {
                draft.removeModel(model.id)
                Task {
                    await models.remove(model)
                    if !models.installed.contains(model.id) {
                        var next = app.settings
                        next.removeModel(model.id)
                        do { try app.save(next) } catch { self.error = error.localizedDescription }
                    }
                }
            }
        } message: { model in
            Text(model.name + " · " + l("Active engines will switch back to Apple.", "使用这个模型的引擎将切回 Apple。"))
        }
    }

    private func menu(_ model: ModelPreset) -> some View {
        Menu {
            Button(l("Import folder", "导入文件夹"), systemImage: "folder") { importing = model }
            if models.installed.contains(model.id) {
                Button(l("Reinstall", "重新安装"), systemImage: "arrow.clockwise") { models.install(model) }
            }
            if models.installed.contains(model.id) || models.paused.contains(model.id) {
                Button(l("Delete files", "删除文件"), systemImage: "trash", role: .destructive) { deleting = model }
            }
        } label: { Image(systemName: "ellipsis.circle").font(.title3).frame(minWidth: 40, minHeight: 32) }
        .disabled(models.progress[model.id] != nil).accessibilityLabel(l("Options", "选项"))
    }

    private func activate(_ model: ModelPreset) {
        if model.id == ModelLibrary.mt { draft.text = .mlx }
        if model.kind == "ocr" { draft.ocr = .paddle }
        if let engine = SpeechEngine.allCases.first(where: { $0.modelID == model.id }) { draft.speech = engine }
    }

    private func active(_ model: ModelPreset) -> Bool {
        draft.speech.modelID == model.id || (draft.text == .mlx && model.id == ModelLibrary.mt) ||
            (draft.ocr == .paddle && model.kind == "ocr")
    }
    private func title(_ model: ModelPreset) -> String {
        if model.kind == "ocr" { return l("Text recognition", "文字识别") }
        return model.kind == "asr" ? l("Transcription", "语音识别") : l("Translation", "翻译")
    }
    private func size(_ model: ModelPreset) -> String {
        ByteCountFormatter.string(fromByteCount: model.size, countStyle: .file)
    }
}

extension Preferences {
    mutating func removeModel(_ id: String) {
        if text == .mlx && id == ModelLibrary.mt { text = .apple }
        if speech.modelID == id { speech = .apple }
        if ocr == .paddle && id == "ppocr-v6-small" { ocr = .vision }
    }
}
