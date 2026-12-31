import SwiftUI
import Translation

/// TranslationSession must live inside SwiftUI's translationTask on iOS 18.
/// Keep each continuation bound to its own job, including across cancellation.
@MainActor @Observable final class SystemTranslation {
    struct Job {
        let id: UUID
        let pair: LanguagePair
        let sources: [String]
        let reply: CheckedContinuation<[String], Error>
    }
    private(set) var configuration: TranslationSession.Configuration?
    private(set) var current: Job?
    private var queue: [Job] = []
    private var lastPair: LanguagePair?

    func translate(_ texts: [String], pair: LanguagePair) async throws -> [String] {
        if texts.isEmpty { return [] }
        return try await submit(texts, pair: pair)
    }

    /// Complete any Apple language download before microphone capture begins.
    func prepare(_ pair: LanguagePair) async throws {
        _ = try await submit([], pair: pair)
    }

    private func submit(_ texts: [String], pair: LanguagePair) async throws -> [String] {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { reply in
                queue.append(Job(id: id, pair: pair, sources: texts, reply: reply))
                advance()
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        if current?.id == id {
            current?.reply.resume(throwing: CancellationError())
            current = nil
            advance()
        } else if let index = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: index).reply.resume(throwing: CancellationError())
        }
    }

    private func advance() {
        guard current == nil, !queue.isEmpty else { return }
        let job = queue.removeFirst()
        current = job
        if lastPair == job.pair, configuration != nil {
            configuration?.invalidate()
        } else {
            lastPair = job.pair
            configuration = .init(source: job.pair.from.locale, target: job.pair.to.locale)
        }
    }

    func run(_ job: Job, session: TranslationSession) async {
        guard current?.id == job.id else { return }
        do {
            try Task.checkCancellation()
            let status = await LanguageAvailability().status(from: job.pair.from.locale, to: job.pair.to.locale)
            guard status != .unsupported else {
                #if targetEnvironment(simulator)
                throw PatterError(l("Apple Translate is unavailable in this simulator. Use a paired Mac or another engine.",
                                    "此模拟器无法使用 Apple 翻译，请连接 Mac 或切换引擎。"))
                #else
                throw PatterError(l("Apple Translate doesn’t support this pair. Choose another engine in Settings.",
                                    "Apple 翻译暂不支持这组语言，请在设置中选择其他引擎。"))
                #endif
            }
            if status == .supported { try await session.prepareTranslation() }
            try Task.checkCancellation()
            if job.sources.isEmpty {
                guard current?.id == job.id else { return }
                job.reply.resume(returning: [])
                current = nil
                advance()
                return
            }
            let requests = job.sources.enumerated().map {
                TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset))
            }
            let responses = try await session.translations(from: requests)
            guard responses.count == requests.count else {
                throw PatterError(l("Some lines weren’t translated.", "部分文字未翻译。"))
            }
            guard current?.id == job.id else { return }
            job.reply.resume(returning: responses.map(\.targetText))
        } catch {
            guard current?.id == job.id else { return }
            job.reply.resume(throwing: error)
        }
        current = nil
        advance()
    }
}

extension View {
    func systemTranslation(_ engine: SystemTranslation) -> some View {
        let job = engine.current
        return translationTask(engine.configuration) { session in
            if let job { await engine.run(job, session: session) }
        }
    }
}
