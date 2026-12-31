import Foundation
import PatterLanguageKit

@MainActor final class TranslationService {
    let system = SystemTranslation()
    nonisolated let consent: any SharingAuthorizing
    let models: ModelLibrary
    private struct Key: Hashable {
        let pair: LanguagePair
        let source: String
        let context: String?
    }
    private var cache: [Key: (Date, String)] = [:]
    private var active: Preferences?

    init(models: ModelLibrary, consent: (any SharingAuthorizing)? = nil) {
        self.models = models
        self.consent = consent ?? SharingConsent()
    }

    func reset() {
        if let id = active?.mac?.profile.id { RemoteEndpoint.forget(id) }
        active = nil
        cache = [:]
        consent.revoke()
    }

    func prepareLiveTranslation(_ pair: LanguagePair, prefs: Preferences) async throws {
        if pair.convertsChineseScript { return }
        switch prefs.text {
        case .mac: try await consent.require(.text, at: mac(prefs, speech: false).profile.baseURL)
        case .general, .custom: try await consent.require(.text, at: prefs.mtConnection.base())
        case .mlx: _ = try models.location(ModelLibrary.mt)
        case .apple: try await system.prepare(pair)
        }
    }

    func perform(_ source: String, pair: LanguagePair,
                 using prefs: Preferences, context: String? = nil, draft: Bool = false,
                 onPartial: (@MainActor (String) -> Void)? = nil) async throws -> String {
        try Task.checkCancellation()
        guard !source.trimmed.isEmpty else { return "" }
        guard source.utf8.count <= 65_536 else {
            throw PatterError(l("Split this text into smaller sections.", "请分段翻译较长的内容。"))
        }
        if pair.from == pair.to { return source }
        let target = TranslationTarget(pair.to.modelName)
        if pair.convertsChineseScript { return target.display(source) }
        if active != prefs { active = prefs; cache = [:] }
        let key = Key(pair: pair, source: source, context: context)
        if let (time, value) = cache[key], Date().timeIntervalSince(time) < 600 { return value }

        let value: String
        switch prefs.text {
        case .apple:
            value = try await system.translate([source], pair: pair).first ?? ""
        case .mlx:
            let input = LocalInferenceInput(targetLanguage: pair.to.modelName, isDraft: draft, text: source,
                                            sourceLanguage: pair.from.modelName, requiresTranslation: true)
            let result = try await LocalModels.infer(input, asr: asrFolder(prefs), mt: models.location(ModelLibrary.mt))
            value = result.translation ?? ""
        case .mac:
            let remote = try mac(prefs, speech: false)
            try await consent.require(.text, at: remote.profile.baseURL)
            value = try await remote.translate(source, to: pair.to.modelName, from: pair.from.modelName, requiresTranslation: true)
        case .general, .custom:
            let service = ModelService(connection: prefs.mtConnection, consent: consent)
            value = try await service.translate(source, pair: pair, structured: prefs.structured, context: context, onPartial: onPartial)
        }
        try Task.checkCancellation()
        let result = target.display(value)
        guard !result.trimmed.isEmpty else { throw PatterError(l("No translation returned.", "没有收到译文。")) }
        if active == prefs && !draft {
            if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
            cache[key] = (Date(), result)
        }
        return result
    }

    func batch(_ texts: [String], pair: LanguagePair, prefs: Preferences) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        let target = TranslationTarget(pair.to.modelName)
        if pair.convertsChineseScript { return texts.map(target.display) }
        let values: [String]
        switch prefs.text {
        case .apple:
            values = try await system.translate(texts, pair: pair)
        case .mac:
            let remote = try mac(prefs, speech: false)
            try await consent.require(.text, at: remote.profile.baseURL)
            values = try await remote.translateBatch(texts, to: pair.to.modelName, from: pair.from.modelName, requiresTranslation: true)
        case .mlx:
            let input = LocalInferenceInput(targetLanguage: pair.to.modelName, texts: texts,
                                            sourceLanguage: pair.from.modelName, requiresTranslation: true)
            let result = try await LocalModels.infer(input, asr: asrFolder(prefs), mt: models.location(ModelLibrary.mt))
            values = result.translations ?? []
        case .general, .custom:
            let context = texts.joined(separator: "\n")
            var results = [String]()
            for text in texts {
                results.append(try await perform(text, pair: pair, using: prefs, context: context))
            }
            values = results
        }
        guard values.count == texts.count, !values.contains(where: { $0.trimmed.isEmpty }) else { throw PatterError(l("Some lines are missing.", "部分行缺少译文。")) }
        return values.map(target.display)
    }

    func asrFolder(_ prefs: Preferences) -> URL? {
        guard prefs.speech == .mlx else { return nil }
        return try? models.location("asr")
    }

    func speechEndpoint(_ prefs: Preferences) throws -> RemoteEndpoint {
        if prefs.speech == .mac { return try mac(prefs, speech: true) }
        let connection = prefs.transcriber
        guard connection.configured else { throw PatterError(l("Set up speech recognition first.", "请先配置听写服务。")) }
        let profile = RemoteProfile(name: connection.host, baseURL: try connection.base(), asrModel: connection.model)
        return try RemoteEndpoint(profile, token: connection.key)
    }

    private func mac(_ prefs: Preferences, speech: Bool) throws -> RemoteEndpoint {
        guard let mac = prefs.mac, !(speech ? mac.profile.asrModel : mac.profile.mtModel).isEmpty else {
            throw PatterError(l("Pair a Mac with this feature enabled.", "请配对已启用此功能的 Mac。"))
        }
        return try mac.client()
    }
}
