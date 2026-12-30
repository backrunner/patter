import AppKit
import SwiftUI

/// Opens an image or a PDF and shows its translation one page at a time.
struct DocumentTranslationView: View {
    @ObservedObject var state: AppState
    @ObservedObject var document: DocumentTranslation
    @ObservedObject private var library: ModelLibrary
    @AppStorage("screenTargetLanguage") private var target = PatterLanguages.localTarget
    @State private var engine: TranslationEngineSummary?
    @State private var previousTitle = WindowShortcuts.Action.previousPage.combination?.title
    @State private var nextTitle = WindowShortcuts.Action.nextPage.combination?.title

    init(state: AppState, document: DocumentTranslation) {
        self.state = state; self.document = document; self.library = state.library
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack {
                        Button(l("Paste Image", "粘贴图片")) {
                            do {
                                guard let image = try TranslationImage.pasted() else { throw TranslationImage.missing }
                                document.open(image, target: target, state: state)
                            } catch { state.issue = error.localizedDescription }
                        }.help(l("Paste a screenshot or image (⌘V)", "粘贴截图或图片（⌘V）"))
                        Button(l("Open…", "打开…"), action: choose)
                    }
                } label: {
                    Text(document.name.isEmpty ? l("Image or PDF", "图片或 PDF") : document.name).lineLimit(1).truncationMode(.middle)
                }
                TranslationLanguagePicker(target: $target, allowOriginal: false)
                imageModel
                if let engine {
                    LabeledContent(l("Translation", "翻译")) {
                        Button { state.page = .connections } label: { Label(engine.title, systemImage: engine.icon).lineLimit(1) }
                            .buttonStyle(QuietButtonStyle()).padding(.trailing, -8)
                            .foregroundStyle(engine.exposure == .thirdParty ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                            .help([engine.model, l("Choose where translation runs", "选择翻译在哪里运行")].filter { !$0.isEmpty }.joined(separator: "\n"))
                    }
                }
            } footer: {
                if !document.isOpen { SettingsFooter(l("Drop a file here or paste an image with ⌘V.", "可拖入文件或按 ⌘V 粘贴图片。")) }
            }
            if !document.status.isEmpty {
                Text(document.status).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if document.pages.indices.contains(document.viewed) { page(document.pages[document.viewed]) }
        }
        .formStyle(.grouped)
        .floatingBar { if document.busy || document.isOpen && !document.isFinished { progress } }
        .translationDrop(allowPDF: true) { result in
            switch result {
            case .success(let image): document.open(image, target: target, state: state)
            case .failure(let error): state.issue = error.localizedDescription
            }
        }
        .onAppear {
            engine = .current()
            previousTitle = WindowShortcuts.Action.previousPage.combination?.title
            nextTitle = WindowShortcuts.Action.nextPage.combination?.title
        }
        .onChange(of: document.working) { _, _ in engine = .current() }
        .onChange(of: target) { _, language in document.retarget(language) }
        .onReceive(NotificationCenter.default.publisher(for: ScreenShortcuts.didChange).receive(on: DispatchQueue.main)) { _ in
            previousTitle = WindowShortcuts.Action.previousPage.combination?.title
            nextTitle = WindowShortcuts.Action.nextPage.combination?.title
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = DocumentTranslation.types
        guard panel.runModal() == .OK, let url = panel.url else { return }
        document.open(url, target: target, state: state)
    }

    // MARK: Page

    private func page(_ page: DocumentTranslation.Page) -> some View {
        Section {
            ForEach(page.blocks) { block in
                VStack(alignment: .leading, spacing: 4) {
                    Text(block.text).foregroundStyle(.secondary)
                    if let translation = block.translation, translation != block.text { Text(translation).fontWeight(.medium) }
                }.textSelection(.enabled)
            }
            if page.blocks.isEmpty {
                Text(page.isFinished ? l("No text on this page.", "此页没有文字。")
                    : document.working == document.viewed ? l("Reading this page…", "正在识别此页…") : l("Not translated yet.", "尚未翻译。"))
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack(spacing: 14) {
                if document.pages.count > 1 { pager } else { Text(l("Translation", "译文")) }
                Spacer()
                if document.pages.count > 1 {
                    CopyButton(title: l("Copy All", "复制全部"), value: document.text()).disabled(!document.pages.contains(where: \.isFinished))
                        .help(l("Copy every translated page", "复制所有已翻译的页面"))
                }
                CopyButton(title: document.pages.count > 1 ? l("Copy Page", "复制本页") : l("Copy", "复制"), value: document.text(page: document.viewed)).disabled(!page.isFinished)
                Button(l("Close", "关闭")) { document.close() }
            }.buttonStyle(.borderless)
        }
        .id(document.viewed)
    }

    private var pager: some View {
        HStack(spacing: 6) {
            Button { if document.viewed > 0 { document.viewed -= 1 } } label: { Image(systemName: "chevron.left") }
                .windowShortcut(.previousPage) { if document.viewed > 0 { document.viewed -= 1 } }
                .disabled(document.viewed == 0)
                .help(WindowShortcuts.Action.previousPage.help("Previous page", "上一页", title: previousTitle))
                .accessibilityLabel(l("Previous page", "上一页"))
            TextField(l("Page", "页码"), value: Binding(get: { document.viewed + 1 }, set: { document.viewed = min(max(1, $0), document.pages.count) - 1 }), format: .number.grouping(.never))
                .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.center).monospacedDigit().frame(width: 46)
            Text(l("of \(document.pages.count)", "/ \(document.pages.count) 页")).monospacedDigit().foregroundStyle(.secondary)
            Button { if document.viewed < document.pages.count - 1 { document.viewed += 1 } } label: { Image(systemName: "chevron.right") }
                .windowShortcut(.nextPage) { if document.viewed < document.pages.count - 1 { document.viewed += 1 } }
                .disabled(document.viewed >= document.pages.count - 1)
                .help(WindowShortcuts.Action.nextPage.help("Next page", "下一页", title: nextTitle))
                .accessibilityLabel(l("Next page", "下一页"))
        }
    }

    // MARK: Progress

    private var progress: some View {
        let done = document.pages.filter(\.isFinished).count, count = document.pages.count
        return GlassGroup {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    if document.busy { ProgressView().controlSize(.small) }
                    Text(count == 1 ? (document.busy ? l("Translating…", "正在翻译…") : l("Stopped", "已停止"))
                        : document.working.map { l("Translating page \($0 + 1) · \(done) of \(count) done", "正在翻译第 \($0 + 1) 页 · 已完成 \(done) / \(count) 页") }
                            ?? l("Stopped · \(done) of \(count) pages done", "已停止 · 已完成 \(done) / \(count) 页"))
                        .monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .glassSurface(in: Capsule())
                Spacer()
                if document.busy {
                    Button { document.pause() } label: { Label(l("Stop", "停止"), systemImage: "stop.fill") }
                        .glassButtonStyle(prominent: true).tint(.red).controlSize(.large)
                } else {
                    Button { document.resume() } label: { Label(l("Continue", "继续"), systemImage: "play.fill") }
                        .glassButtonStyle(prominent: true).controlSize(.large)
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    /// Turns the OCR model on, downloading it first when needed.
    @ViewBuilder private var imageModel: some View {
        let inUse = library.model(inUseFor: "ocr")
        if let model = inUse ?? library.presets.first(where: { $0.kind == "ocr" }) {
            let download = library.downloads[model.id]
            ModelSwitchRow(title: ModelText.title("ocr"),
                           detail: download.map(ModelText.progress) ?? library.failures[model.id] ?? ModelText.purpose("ocr"),
                           model: model, library: library, isOn: inUse != nil) { on in
                if on { library.use(model) } else if inUse != nil { library.disableOptionalModel("ocr") } else { library.cancel(model.id) }
            }
            .disabled(state.running || document.busy)
        }
    }
}
