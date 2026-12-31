import AVFoundation
import Observation

@MainActor @Observable final class LiveSession {
    enum Phase { case idle, preparing, listening, finishing }
    private(set) var phase = Phase.idle
    private(set) var direction = LanguagePair()
    private(set) var turns = [Entry]()
    private(set) var draft = ""
    private(set) var draftTranslation = ""
    private(set) var level: Float = 0
    private(set) var elapsed: Double = 0
    private(set) var translating = Set<UUID>()
    private(set) var supportsDrafts = true
    var failure: String?
    private(set) var failureSettings = SettingsPage.speech
    var translationFailure: String?
    private var offset: Double = 0
    private var session = UUID()
    private var generation = UUID()
    private var draftVersion = UUID()
    private var preferences = Preferences()
    private var translate = true
    @ObservationIgnored private weak var service: TranslationService?
    @ObservationIgnored private weak var history: HistoryStore?
    @ObservationIgnored private var mic: (any SpeechInput)?
    @ObservationIgnored private var recognizer: Recognizer?
    @ObservationIgnored private var capture: Task<Void, Never>?
    @ObservationIgnored private var recognition: Task<Void, Never>?
    @ObservationIgnored private var draftTask: Task<Void, Never>?
    @ObservationIgnored private var translation: Task<Void, Never>?
    @ObservationIgnored private var backlog = SpeechBacklog()
    @ObservationIgnored private var pending = [UUID]()

    var active: Bool { phase != .idle }
    var text: String {
        let join = ["zh-Hans", "zh-Hant", "ja", "yue"].contains(direction.from.code) ? "" : " "
        return (turns.map(\.source) + [draft]).filter { !$0.isEmpty }.joined(separator: join)
    }

    func start(_ app: AppModel, pair: LanguagePair, translate: Bool = true) {
        guard !active else { return }
        app.playback.stop()
        start(Microphone(), pair: pair, translate: translate, settings: app.settings,
              service: app.service, history: app.history)
    }

    func start(_ input: any SpeechInput, pair: LanguagePair, translate: Bool,
               settings: Preferences, service: TranslationService, history: HistoryStore?) {
        guard !active else { return }
        cancel()
        self.service = service
        self.history = history
        self.translate = translate
        direction = pair
        preferences = settings
        offset = turns.last.map { ($0.end ?? 0) + 0.2 } ?? 0
        elapsed = 0
        let initial = turns.count
        failure = nil
        failureSettings = .speech
        translationFailure = nil
        phase = .preparing
        let id = generation
        capture = Task { [weak self] in
            guard let self else { return }
            do {
                let decoder = try await Recognizer.prepare(pair.from, prefs: self.preferences, service: service)
                try Task.checkCancellation()
                self.recognizer = decoder
                if translate {
                    self.failureSettings = .text
                    try await service.prepareLiveTranslation(pair, prefs: self.preferences)
                    try Task.checkCancellation()
                    self.failureSettings = .speech
                }
                self.supportsDrafts = decoder.allowsDrafts
                let stream = try SpeechSegments(drafts: decoder.allowsDrafts)
                try await input.start()
                guard self.generation == id else { input.stop(); return }
                self.mic = input
                self.phase = .listening
                try await input.consume { samples, start in
                    guard self.generation == id else { throw CancellationError() }
                    let power = samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(max(1, samples.count))
                    self.level = max(self.level * 0.76, min(1, power.squareRoot() * 9))
                    self.elapsed = Double(start + UInt64(samples.count)) / 16000
                    try self.append(stream.accept(samples, at: start), id: id)
                }
                try Task.checkCancellation()
                try self.append(stream.finish(), id: id)
                await self.recognition?.value
                await self.translation?.value
                guard self.generation == id else { return }
                if self.turns.count == initial {
                    self.failure = l("No speech detected. Move closer to the microphone and try again.", "没有听清，请靠近麦克风重试。")
                }
                self.cancel()
            } catch {
                if self.generation == id { self.fail(error) }
            }
        }
    }

    func finish() {
        if phase == .preparing { cancel(); return }
        guard phase == .listening else { return }
        phase = .finishing
        mic?.stop()
        mic = nil
        level = 0
    }

    func cancel() {
        generation = UUID()
        capture?.cancel()
        capture = nil
        mic?.stop()
        mic = nil
        recognition?.cancel()
        recognition = nil
        recognizer?.cancel()
        recognizer = nil
        clearDraft()
        translation?.cancel()
        translation = nil
        translating = []
        pending = []
        backlog = SpeechBacklog()
        level = 0
        phase = .idle
    }

    func clear() {
        cancel()
        turns = []
        failure = nil
        translationFailure = nil
        session = UUID()
        elapsed = 0
    }

    private func fail(_ error: Error) {
        if !(error is CancellationError) { failure = error.localizedDescription }
        cancel()
    }

    private func append(_ pieces: [SpeechPiece], id: UUID) throws {
        for part in pieces { try backlog.offer(part) }
        guard recognition == nil, !pieces.isEmpty, let recognizer else { return }
        recognition = Task { [weak self] in
            guard let self else { return }
            defer { if id == self.generation { self.recognition = nil } }
            while id == self.generation, let part = self.backlog.next() {
                do {
                    let value = try await recognizer.recognize(part) { [weak self] text in
                        guard let self, id == self.generation, self.backlog.isCurrent(part) else { return }
                        self.preview(text)
                    }
                    try Task.checkCancellation()
                    guard id == self.generation else { return }
                    if part.draft {
                        if self.backlog.isCurrent(part), let value { self.preview(value) }
                    } else {
                        self.clearDraft()
                        if let value, !value.isEmpty { self.commit(value, part: part) }
                    }
                } catch {
                    if self.generation == id && !part.draft { self.fail(error) }
                }
            }
        }
    }

    private func clearDraft() {
        draftVersion = UUID()
        draftTask?.cancel()
        draftTask = nil
        draft = ""
        draftTranslation = ""
    }

    private func preview(_ source: String) {
        guard !source.isEmpty, source != draft else { return }
        clearDraft()
        draft = source
        guard translate, translationFailure == nil, let service else { return }
        let version = draftVersion
        draftTask = Task { [weak self, direction, preferences] in
            do {
                try await Task.sleep(for: .milliseconds(220))
                let result = try await service.perform(source, pair: direction, using: preferences, draft: true)
                if self?.draftVersion == version { self?.draftTranslation = result }
            } catch {
                // A final follows every draft. Keep recording through a cancelled or slow preview.
            }
        }
    }

    private func commit(_ source: String, part: SpeechPiece) {
        let entry = Entry(source: source, result: "", pair: direction, session: session,
                          start: offset + part.start, end: offset + part.end)
        turns.append(entry)
        if translate && translationFailure == nil { enqueue(entry.id) }
    }

    func retry(_ app: AppModel) {
        guard !active else { return }
        service = app.service
        history = app.history
        preferences = app.settings
        translationFailure = nil
        for entry in turns where entry.result.isEmpty { enqueue(entry.id) }
    }

    private func enqueue(_ id: UUID) {
        guard let service, !translating.contains(id) else { return }
        pending.append(id)
        translating.insert(id)
        guard translation == nil else { return }
        let version = generation
        translation = Task { [weak self] in
            guard let self else { return }
            defer { if self.generation == version { self.translation = nil } }
            while self.generation == version, !self.pending.isEmpty {
                let next = self.pending.removeFirst()
                guard let index = self.turns.firstIndex(where: { $0.id == next }) else { continue }
                let entry = self.turns[index]
                do {
                    let result = try await service.perform(entry.source, pair: entry.pair, using: self.preferences)
                    try Task.checkCancellation()
                    guard self.generation == version else { return }
                    self.turns[index].result = result
                    self.translating.remove(next)
                    if self.preferences.saveHistory { self.history?.record(self.turns[index]) }
                } catch {
                    guard self.generation == version else { return }
                    self.translationFailure = error.localizedDescription
                    self.pending = []
                    self.translating = []
                    return
                }
            }
        }
    }
}
