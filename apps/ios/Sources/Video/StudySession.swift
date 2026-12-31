import Foundation
import PhotosUI
import SwiftUI

@MainActor protocol StudyServices {
    var settings: Preferences { get }
    var service: TranslationService { get }
}

extension AppModel: StudyServices {}

@MainActor @Observable final class StudySession {
    enum FailureStage {
        case open, speech, youtube, translation
        var settings: SettingsPage? {
            switch self {
            case .open: nil
            case .speech: .speech
            case .youtube: .youtube
            case .translation: .text
            }
        }
    }
    let player = PracticePlayer()
    var pair = LanguagePair(from: .english, to: .chinese)
    private(set) var lessonID = UUID()
    private(set) var rows = [Entry]()
    private(set) var index = 0
    var current: Entry? { rows.indices.contains(index) ? rows[index] : nil }
    var name = ""
    var status: String?
    var fraction: Double?
    var problem: String?
    var failedAt = FailureStage.open
    var busy: Bool { status != nil }
    var opened: Bool { player.loaded || !rows.isEmpty || audio != nil }
    var needsTranscription: Bool { audio != nil && !transcribed }
    var needsTranslation: Bool { rows.contains { $0.result.isEmpty } }
    var hasChanges: Bool { !rows.isEmpty || busy }
    private var audio: MediaFile?
    private var transcribed = false
    private var resumeTime: Double = 0
    private var version = UUID()
    @ObservationIgnored private var job: Task<Void, Never>?

    init() {
        // AVPlayer and YouTube tick several times per second. Only invalidate
        // the subtitle list when the active line actually changes.
        player.timeChanged = { [weak self] in self?.sync() }
    }

    func close() {
        cancel()
        player.close()
        problem = nil
        name = ""
        resetRows()
    }

    private func resetRows() {
        lessonID = UUID()
        index = 0
        rows = []
        audio = nil
        transcribed = false
        resumeTime = 0
    }

    /// Restoring never starts ASR or translation. Missing lines can be
    /// translated explicitly, using the user's current provider.
    func restore(_ lesson: SavedLesson) throws {
        let video = try lesson.video()
        guard lesson.rows.indices.contains(lesson.summary.index) else { throw CocoaError(.fileReadCorruptFile) }
        close()
        lessonID = lesson.summary.id
        name = lesson.summary.title
        pair = lesson.summary.pair
        index = lesson.summary.index
        rows = lesson.rows
        if let video { player.use(video, startingAt: current?.start) }
    }

    func attachPlayback(_ media: MediaFile) {
        guard !rows.isEmpty, player.video == nil else { return }
        player.use(media, startingAt: current?.start ?? 0)
    }

    func cancel() {
        version = UUID()
        job?.cancel()
        job = nil
        status = nil
        fraction = nil
    }

    private func begin(_ jobTitle: String, work: @escaping @MainActor () async throws -> Void) {
        cancel()
        player.pause()
        problem = nil
        status = jobTitle
        let id = version
        job = Task {
            defer {
                if id == version {
                    self.status = nil
                    self.fraction = nil
                    self.job = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await work()
            } catch {
                if id == version && !Task.isCancelled && !(error is CancellationError) {
                    self.problem = error.localizedDescription
                }
            }
        }
    }

    func youtube(_ video: YouTubeVideo, captions: [Cue], app: AppModel) {
        close()
        name = "YouTube"
        player.use(video)
        if !captions.isEmpty {
            setCaptions(captions)
            translate(app)
        }
    }

    func transcribeLink(_ app: AppModel) {
        guard !busy, let video = player.video, rows.isEmpty else { return }
        guard let profile = app.settings.youTube, profile.configured else {
            app.openSettings(.youtube)
            return
        }
        failedAt = .youtube
        begin(l("Transcribing with Gemini…", "正在用 Gemini 转写…")) {
            let cues = try await ModelService.transcribe(video, language: self.pair.from, using: profile,
                                                         consent: app.service.consent)
            try Task.checkCancellation()
            self.setCaptions(cues)
            try await self.translateRows(app)
        }
    }

    func importCaptions(_ file: URL, app: AppModel, replace: Bool) {
        failedAt = .open
        begin(l("Reading subtitles…", "正在读取字幕…")) {
            let result = try await Task.detached { try CaptionFile.parse(LocalData.text(at: file)) }.value
            try Task.checkCancellation()
            if replace { self.player.close(); self.name = file.deletingPathExtension().lastPathComponent }
            self.setCaptions(result)
            try await self.translateRows(app)
        }
    }

    func paste(_ cues: [Cue], app: any StudyServices, replace: Bool) {
        if replace { close(); name = l("Subtitles", "字幕") }
        setCaptions(cues)
        translate(app)
    }

    private func setCaptions(_ cues: [Cue]) {
        resetRows()
        rows = cues.map { $0.entry(pair) }
        sync()
    }

    func importMedia(_ file: MediaFile, app: any StudyServices, attach: Bool) {
        failedAt = .open
        begin(l("Opening media…", "正在打开媒体…")) {
            try await self.useAudio(file, app: app, attach: attach)
        }
    }

    func importVideo(_ item: PhotosPickerItem, app: AppModel, attach: Bool, playbackOnly: Bool = false) {
        failedAt = .open
        begin(l("Loading video…", "正在载入视频…")) {
            guard let file = try await item.loadTransferable(type: MediaFile.self) else {
                throw PatterError(l("Can’t open this video.", "无法打开此视频。"))
            }
            try Task.checkCancellation()
            if playbackOnly { self.attachPlayback(file) }
            else { try await self.useAudio(file, app: app, attach: attach) }
        }
    }

    private func useAudio(_ file: MediaFile, app: any StudyServices, attach: Bool) async throws {
        if !attach {
            player.use(file)
            name = file.url.lastPathComponent.hasPrefix("Patter-") ? l("Video", "视频") : file.url.deletingPathExtension().lastPathComponent
        }
        resetRows()
        audio = file
        try await transcribe(app)
    }

    func resume(_ app: AppModel) {
        if failedAt == .youtube && rows.isEmpty {
            transcribeLink(app)
        } else if needsTranscription {
            begin(l("Transcribing…", "正在转写…")) { try await self.transcribe(app) }
        } else { translate(app) }
    }

    func correction(for entry: Entry) -> LineCorrection? {
        guard !busy else { return nil }
        return LineCorrection(entry: entry) { [weak self] source, result in
            guard let self, !self.busy, self.pair == entry.pair,
                  let i = self.rows.firstIndex(of: entry) else { return false }
            self.rows[i].source = source
            self.rows[i].result = result
            if self.failedAt == .translation && !self.needsTranslation { self.problem = nil }
            return true
        }
    }

    func change(_ pair: LanguagePair, app: AppModel) {
        guard pair != self.pair else { return }
        cancel()
        self.pair = pair
        rows = rows.map { item in
            Entry(id: item.id, date: item.date, source: item.source, result: "", pair: pair, start: item.start, end: item.end)
        }
        // A change of the translation language never re-uploads audio.
        translate(app)
    }

    func translate(_ app: any StudyServices) {
        begin(l("Translating…", "正在翻译…")) { try await self.translateRows(app) }
    }

    private func transcribe(_ app: any StudyServices) async throws {
        guard let audio else { return }
        failedAt = .speech
        status = l("Transcribing…", "正在转写…")
        let decoder = try await Recognizer.prepare(pair.from, prefs: app.settings, service: app.service, file: true)
        defer { decoder.cancel() }
        let id = version
        // Publish the first bilingual line quickly, then use small batches.
        // Keep dual MLX workloads in separate passes to avoid repeatedly
        // swapping ASR and MT weights on memory-constrained devices.
        let incremental = app.settings.speech != .mlx || app.settings.text != .mlx
        var pending = [Int]()
        var translationError: Error?
        try await MediaAudio.process(audio, resumeAt: resumeTime) { [weak self] part, duration in
            try Task.checkCancellation()
            guard let self, self.version == id else { throw CancellationError() }
            let value = try await decoder.recognize(part) ?? ""
            try Task.checkCancellation()
            guard self.version == id else { throw CancellationError() }
            if !value.trimmed.isEmpty {
                if incremental && translationError == nil { pending.append(self.rows.count) }
                self.rows.append(Entry(source: value, result: "", pair: self.pair, start: part.start, end: part.end))
                if self.player.time >= part.start { self.sync() }
            }
            self.resumeTime = part.end
            let progress = min(1, part.end / duration)
            self.fraction = progress
            guard incremental, translationError == nil, !pending.isEmpty,
                  self.rows.count == 1 || pending.count >= 6 else { return }
            do {
                try await self.translateRows(app, indexes: pending)
            } catch {
                try Task.checkCancellation()
                // Keep transcribing after a refusal or a translator outage.
                // Retry only after a user action, without re-sending audio.
                translationError = error
            }
            try Task.checkCancellation()
            guard self.version == id else { throw CancellationError() }
            pending.removeAll(keepingCapacity: true)
            self.failedAt = .speech
            self.fraction = progress
            self.status = translationError == nil ? l("Transcribing…", "正在转写…") :
                l("Transcribing · translation paused", "正在转写 · 翻译已暂停")
        }
        try Task.checkCancellation()
        guard !rows.isEmpty else {
            resumeTime = 0
            throw PatterError(l("No speech detected in this track.", "未在这条音轨中识别到语音。"))
        }
        transcribed = true
        if player.video != nil { self.audio = nil }
        if let translationError { failedAt = .translation; throw translationError }
        try await translateRows(app)
    }

    private func translateRows(_ app: any StudyServices, indexes: [Int]? = nil) async throws {
        failedAt = .translation
        let prefs = app.settings
        let missing = indexes ?? rows.indices.filter { rows[$0].result.isEmpty }
        guard !missing.isEmpty else { return }
        let size = [.general, .custom].contains(prefs.text) ? 1 : 8
        for i in stride(from: 0, to: missing.count, by: size) {
            try Task.checkCancellation()
            let group = missing[i..<min(i + size, missing.count)]
            fraction = Double(i) / Double(missing.count)
            status = l("Translating", "正在翻译") + "  \(i) / \(missing.count)"
            let values: [String]
            if size == 1 {
                let index = group.first!
                let context = rows[max(index - 1, 0)..<min(index + 2, rows.count)].map(\.source).joined(separator: "\n")
                values = [try await app.service.perform(rows[index].source, pair: pair, using: prefs, context: context)]
            } else {
                values = try await app.service.batch(group.map { rows[$0].source }, pair: pair, prefs: prefs)
            }
            try Task.checkCancellation()
            for (index, value) in zip(group, values) { rows[index].result = value }
        }
    }

    func sync() {
        guard let next = CaptionFile.index(at: player.time, in: rows), next != index else { return }
        index = next
        if player.mode != .continuous { player.focus(rows[index]) }
    }

    func select(_ next: Int, app: AppModel) {
        guard rows.indices.contains(next) else { return }
        index = next
        app.playback.stop()
        if player.ready { player.replay(rows[next]) }
        else { app.playback.toggle(rows[next].source, language: pair.from) }
    }

    func replay(_ app: AppModel) { select(index, app: app) }

    func togglePlayback() {
        if player.playing { player.pause(); return }
        if player.pausedAfterLine && current != nil {
            if rows.indices.contains(index + 1) { index += 1 }
            if let current { player.replay(current) }
            return
        }
        if let current { player.focus(current) }
        player.play()
    }

    func scrub(to seconds: Double) {
        player.scrub(to: seconds)
        sync()
        if let current { player.focus(current) }
    }
}
