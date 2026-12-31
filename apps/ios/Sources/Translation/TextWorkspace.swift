import Foundation
import Observation

@MainActor @Observable final class TextWorkspace {
    private(set) var input = ""
    private(set) var result = ""
    private(set) var busy = false
    private(set) var displayed: Entry?
    private(set) var origin: String?
    var failure: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var revision = UUID()

    func edit(_ text: String, app: AppModel) {
        guard text != input else { return }
        input = text
        schedule(app, immediately: false)
    }

    func changePair(_ pair: LanguagePair, app: AppModel) {
        if app.pair.reversed == pair, let displayed { input = displayed.result }
        app.pair = pair
        schedule(app, immediately: false)
    }

    func clear() {
        cancel()
        input = ""
        clearResult()
    }

    private func clearResult() {
        result = ""
        failure = nil
        displayed = nil
        origin = nil
    }

    func cancel() {
        revision = UUID()
        task?.cancel()
        task = nil
        busy = false
    }

    func display(_ entry: Entry, label: String? = nil) {
        cancel()
        input = entry.source
        result = entry.result
        displayed = entry
        origin = label ?? l("Saved", "已保存")
        failure = nil
    }

    func schedule(_ app: AppModel, immediately: Bool = true) {
        cancel()
        clearResult()
        app.playback.stop()
        let text = input.trimmed
        guard !text.isEmpty else { return }
        let generation = revision
        let prefs = app.settings, pair = app.pair
        task = Task { [weak self, weak app] in
            do {
                if !immediately { try await Task.sleep(for: .milliseconds(650)) }
                guard let self, let app, self.revision == generation else { return }
                self.busy = true
                self.origin = pair.convertsChineseScript ? l("On device", "本机简繁转换") :
                    (prefs.text == .mac ? "Patter Mac" : prefs.label)
                let value = try await app.service.perform(text, pair: pair, using: prefs) { [weak self] delta in
                    guard self?.revision == generation else { return }
                    self?.result = delta
                }
                try Task.checkCancellation()
                guard self.revision == generation else { return }
                let entry = Entry(source: text, result: value, pair: pair)
                self.displayed = entry
                self.result = value
                if prefs.saveHistory { app.history.record(entry) }
            } catch {
                guard self?.revision == generation else { return }
                if !Task.isCancelled && !(error is CancellationError) { self?.failure = error.localizedDescription }
            }
            if self?.revision == generation {
                self?.busy = false
                self?.task = nil
            }
        }
    }
}
