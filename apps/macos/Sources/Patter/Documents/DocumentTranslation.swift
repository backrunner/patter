import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// Translates an image or PDF file page by page. It is separate from the screen reader, so a screen shortcut
/// or a locked Mac doesn't end a long document.
@MainActor
final class DocumentTranslation: ObservableObject {
    struct Page {
        var blocks: [ScreenText] = []
        var isRead = false
        var isFinished = false
    }
    /// Reads and translates, so tests don't need models.
    struct Work {
        var count: Int
        var read: (Int) async throws -> [ScreenText]
        var translate: ([String], String) async throws -> [String]
    }

    static let types: [UTType] = [.image, .pdf]
    @Published private(set) var name = ""
    @Published private(set) var pages: [Page] = []
    /// The page being read or translated.
    @Published private(set) var working: Int?
    @Published private(set) var status = ""
    /// The page on screen. It comes first, whatever its number.
    @Published var viewed = 0
    private var work: Work?
    private var target = ""
    /// Headers and footers repeat on every page.
    private var known: [String: String] = [:]
    private var task: Task<Void, Never>?

    var busy: Bool { working != nil }
    var isOpen: Bool { !pages.isEmpty }
    var isFinished: Bool { pages.allSatisfy(\.isFinished) }

    func open(_ url: URL, target: String, state: AppState) {
        open(.file(url), target: target, state: state)
    }

    func open(_ image: TranslationImage, target: String, state: AppState) {
        open([image], target: target, state: state)
    }

    /// Finder may open several pictures and PDFs together. Decode only the page being read.
    func open(_ items: [TranslationImage], target: String, state: AppState) {
        enum Source {
            case image(TranslationImage)
            case pdf(PDFPages, Int)
        }
        guard let first = items.first else { return }
        let title: String
        if items.count > 1 { title = l("\(items.count) files", "\(items.count) 个文件") }
        else if case .file(let url) = first { title = url.lastPathComponent }
        else { title = l("Image", "图片") }
        close()
        TextTranslationService.prewarm(target: target)
        do {
            let sources: [Source] = try items.flatMap { item -> [Source] in
                if case .file(let url) = item, url.pathExtension.lowercased() == "pdf" {
                    let pdf = try PDFPages(url: url)
                    return (0..<pdf.count).map { .pdf(pdf, $0) }
                }
                return [.image(item)]
            }
            start(title, Work(count: sources.count, read: { [weak self] index in
                switch sources[index] {
                case let .pdf(pdf, page): return try await self?.read(page, of: pdf) ?? []
                case .image(let image):
                    let decoded = try await image.decode()
                    try Task.checkCancellation()
                    return try await self?.read(decoded) ?? []
                }
            }, translate: { [weak state] texts, language in
                guard let state else { throw CancellationError() }
                return try await state.translateTextBatch(texts, to: language)
            }), target: target)
        } catch { name = title; status = error.localizedDescription }
    }

    func start(_ name: String, _ work: Work, target: String) {
        close()
        self.name = name
        self.work = work
        self.target = target
        pages = Array(repeating: Page(), count: work.count)
        resume()
    }

    func close() {
        pause()
        work = nil
        pages = []
        known = [:]
        name = ""; status = ""; viewed = 0
    }

    /// Finished pages stay, and `resume` goes on from there.
    func pause() {
        task?.cancel()
        task = nil
        working = nil
    }

    /// Translates into another language, without reading the pages again.
    func retarget(_ language: String) {
        guard isOpen, language != target else { return }
        pause()
        target = language
        known = [:]
        for page in pages.indices {
            pages[page].isFinished = false
            for block in pages[page].blocks.indices { pages[page].blocks[block].translation = nil }
        }
        resume()
    }

    func resume() {
        guard task == nil, let work, let first = nextPage else { return }
        status = ""
        working = first
        task = Task {
            // Without this macOS slows the app down while its window is in the background.
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Translating a document")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            do {
                while let page = nextPage {
                    working = page
                    try await process(page, work)
                }
                if pages.allSatisfy(\.blocks.isEmpty), status.isEmpty { status = l("No readable text found.", "没有识别到可读文字。") }
            } catch {
                // A cancelled task no longer owns the state.
                guard !Task.isCancelled else { return }
                status = error.localizedDescription
            }
            working = nil
            task = nil
        }
    }

    /// From the page on screen to the end, then the ones before it.
    private var nextPage: Int? {
        let start = min(max(0, viewed), pages.count)
        return pages[start...].firstIndex { !$0.isFinished } ?? pages[..<start].firstIndex { !$0.isFinished }
    }

    private func process(_ page: Int, _ work: Work) async throws {
        if !pages[page].isRead {
            let blocks = try await work.read(page)
            try Task.checkCancellation()
            pages[page].blocks = blocks
            pages[page].isRead = true
        }
        var pending = [String](), places = [String: [Int]]()
        for (index, block) in pages[page].blocks.enumerated() where block.translation == nil {
            if !DocumentImageReader.hasWords(block.text) { pages[page].blocks[index].translation = block.text }
            else if let translation = known[block.text] { pages[page].blocks[index].translation = translation }
            else {
                if places[block.text] == nil { pending.append(block.text) }
                places[block.text, default: []].append(index)
            }
        }
        for start in stride(from: 0, to: pending.count, by: 8) {
            let texts = Array(pending[start..<min(start + 8, pending.count)])
            let translations = try await work.translate(texts, target)
            try Task.checkCancellation()
            guard translations.count == texts.count else { throw PatterError(l("Missing translation.", "缺少译文。")) }
            for (text, translation) in zip(texts, translations) {
                known[text] = translation
                for index in places[text] ?? [] { pages[page].blocks[index].translation = translation }
            }
        }
        pages[page].isFinished = true
    }

    /// The translation of one page, or of every finished page in order.
    func text(page: Int? = nil) -> String {
        let shown = page.map { [pages[$0]] } ?? pages.filter(\.isFinished)
        return shown.filter { !$0.blocks.isEmpty }.map { $0.blocks.map { $0.translation ?? $0.text }.joined(separator: "\n") }.joined(separator: "\n\n")
    }

    // MARK: Reading

    /// Text stored in the PDF is exact, so only scans and pictures need text recognition.
    private func read(_ index: Int, of pdf: PDFPages) async throws -> [ScreenText] {
        let image = try await pdf.image(index)
        guard await pdf.hasText(index) else { return try await read(image) }
        let regions = try await DocumentImageReader.regions(in: image, dividesShortPages: true)
        guard !regions.isEmpty else { return DocumentImageReader.blocks([.page], [await pdf.text(index)]) }
        var texts = await pdf.text(index, in: regions.map(\.bounds))
        let pictures = regions.indices.filter { texts[$0].isEmpty }
        if !pictures.isEmpty {
            for (region, text) in zip(pictures, try await read(pictures.map { regions[$0] }, in: image)) { texts[region] = text }
        }
        return DocumentImageReader.blocks(regions, texts)
    }

    private func read(_ image: CGImage) async throws -> [ScreenText] {
        try await withModel { model in
            let blocks = try await DocumentImageReader.read(image, with: model)
            try Task.checkCancellation()
            return blocks.isEmpty ? try await DocumentImageReader.vision(image) : blocks
        } otherwise: {
            try await DocumentImageReader.vision(image)
        }
    }

    private func read(_ regions: [DocumentImageReader.Region], in image: CGImage) async throws -> [String] {
        try await withModel { try await DocumentImageReader.texts(of: regions, in: image, with: $0) } otherwise: { regions.map(\.text) }
    }

    /// Uses the OCR model when it is on, and macOS text recognition when it is off or fails.
    private func withModel<Result>(_ read: (LocalModelSetup) async throws -> Result, otherwise fallback: () async throws -> Result) async throws -> Result {
        let model = LocalModelSetup.selected
        guard model.ocr != nil else { return try await fallback() }
        do { return try await read(model) }
        catch {
            try Task.checkCancellation()
            let result = try await fallback()
            try Task.checkCancellation()
            status = l("The image model could not read this file, so macOS text recognition was used. ", "图片识别模型未能读取此文件，已改用 macOS 文字识别。") + error.localizedDescription
            return result
        }
    }
}
