import Foundation
import PatterLanguageKit

/// Text primarily in the user's language goes to their second language (defaulting to English,
/// or adapting to a target language they frequently choose by hand); everything else comes back
/// (or to a per-source target they frequently choose).
/// One rule serves the quick window, selections, rewriting and the Chrome bubble.
struct TranslationDirection: Equatable {
    /// English name of the detected primary language, or nil when the text has no recognizable words.
    let source: String?
    let target: String

    static let secondKey = "translateSecondLanguage"
    static let learnedKey = "translateLearnedTargets"
    static let learningHalfLife: TimeInterval = 14 * 86_400
    static let learningThreshold: Double = 2.5
    static let learningDominanceRatio: Double = 1.2

    private struct LearnedStore: Codable {
        struct Entry: Codable {
            var weight: Double
            var updatedAt: TimeInterval
        }
        var bySource: [String: [String: Entry]] = [:]
    }

    static func primary(_ defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: "screenTargetLanguage") ?? PatterLanguages.localTarget
    }

    static func second(for primary: String, _ defaults: UserDefaults = .standard, now: Date = Date()) -> String {
        if let learned = learnedTarget(forSource: primary, defaults: defaults, now: now) {
            return learned
        }
        let saved = defaults.string(forKey: secondKey) ?? ""
        if !saved.isEmpty, !same(saved, primary) { return saved }
        return fallbackSecond(for: primary)
    }

    static func defaultSecond(for primary: String, _ defaults: UserDefaults = .standard, now: Date = Date()) -> String {
        if let learned = learnedTarget(forSource: primary, defaults: defaults, now: now) {
            return learned
        }
        return fallbackSecond(for: primary)
    }

    static func fallbackSecond(for primary: String) -> String {
        guard same(primary, "English") else { return "English" }
        let preferred = Locale.preferredLanguages.lazy.compactMap { identifier -> String? in
            let language = Locale(identifier: identifier).language
            guard let code = language.languageCode?.identifier, code != "en" else { return nil }
            if code == "zh" { return language.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans" }
            return PatterLanguages.english.localizedString(forLanguageCode: code)
        }.first
        return preferred ?? "Spanish"
    }

    static func canonicalTargetKey(_ target: String) -> String {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let exact = PatterLanguages.targets.first(where: { $0.key.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            return exact.key
        }
        let parsed = TranslationTarget(trimmed)
        if let script = parsed.script {
            return script.rawValue
        }
        return PatterLanguages.targets.first(where: { same($0.key, trimmed) })?.key ?? trimmed
    }

    /// Records a manual target selection for `source`, applying 14-day exponential decay so
    /// recent habits naturally outweigh older ones. When `reverting` is provided, decrements
    /// an immediately-replaced selection on the same input so misclicks do not accumulate.
    static func recordManualTarget(
        _ target: String,
        forSource source: String?,
        reverting previousTarget: String? = nil,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) {
        guard let rawSource = source.flatMap(nonEmpty) else { return }
        let sourceKey = LanguageDetection.languageName(rawSource)
        let normalizedTarget = canonicalTargetKey(target)
        guard !sourceKey.isEmpty, !normalizedTarget.isEmpty, !same(sourceKey, normalizedTarget) else { return }

        let timestamp = now.timeIntervalSince1970
        var store = loadStore(from: defaults)
        var bucket = decayedBucket(store.bySource[sourceKey] ?? [:], at: timestamp)

        if let previousTarget {
            let prevKey = canonicalTargetKey(previousTarget)
            if !prevKey.isEmpty, prevKey != normalizedTarget, let existing = bucket[prevKey] {
                let remaining = existing.weight - 1.0
                if remaining < 0.05 {
                    bucket.removeValue(forKey: prevKey)
                } else {
                    bucket[prevKey] = .init(weight: remaining, updatedAt: timestamp)
                }
            }
        }

        let currentWeight = bucket[normalizedTarget]?.weight ?? 0
        bucket[normalizedTarget] = .init(weight: currentWeight + 1.0, updatedAt: timestamp)
        store.bySource[sourceKey] = bucket.isEmpty ? nil : bucket
        saveStore(store, to: defaults)
    }

    /// Returns the learned target language for `source` once decayed manual usage crosses the
    /// frequency threshold and clearly leads any competing manual choice.
    static func learnedTarget(
        forSource source: String,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) -> String? {
        let sourceKey = LanguageDetection.languageName(source)
        guard !sourceKey.isEmpty else { return nil }
        let store = loadStore(from: defaults)
        guard let rawBucket = store.bySource[sourceKey], !rawBucket.isEmpty else { return nil }

        let timestamp = now.timeIntervalSince1970
        let candidates = decayedBucket(rawBucket, at: timestamp)
            .filter { !same($0.key, sourceKey) }
            .sorted {
                if $0.value.weight != $1.value.weight { return $0.value.weight > $1.value.weight }
                return $0.key < $1.key
            }
        guard let best = candidates.first, best.value.weight >= learningThreshold else { return nil }
        let runnerUp = candidates.dropFirst().first?.value.weight ?? 0
        guard runnerUp == 0 || best.value.weight >= runnerUp * learningDominanceRatio else { return nil }
        return best.key
    }

    static func clearLearnedTargets(forSource source: String? = nil, defaults: UserDefaults = .standard) {
        guard let source = source.flatMap(nonEmpty) else {
            defaults.removeObject(forKey: learnedKey)
            return
        }
        let sourceKey = LanguageDetection.languageName(source)
        var store = loadStore(from: defaults)
        guard store.bySource.removeValue(forKey: sourceKey) != nil else { return }
        saveStore(store, to: defaults)
    }

    private static func decayedBucket(
        _ bucket: [String: LearnedStore.Entry],
        at timestamp: TimeInterval
    ) -> [String: LearnedStore.Entry] {
        var result: [String: LearnedStore.Entry] = [:]
        for (key, entry) in bucket {
            let elapsed = max(0, timestamp - entry.updatedAt)
            let decayed = entry.weight * pow(0.5, elapsed / learningHalfLife)
            if decayed >= 0.05 {
                result[key] = .init(weight: decayed, updatedAt: timestamp)
            }
        }
        return result
    }

    private static func loadStore(from defaults: UserDefaults) -> LearnedStore {
        guard let raw = defaults.string(forKey: learnedKey),
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(LearnedStore.self, from: data) else {
            return LearnedStore()
        }
        return decoded
    }

    private static func saveStore(_ store: LearnedStore, to defaults: UserDefaults) {
        if store.bySource.isEmpty {
            defaults.removeObject(forKey: learnedKey)
            return
        }
        guard let data = try? JSONEncoder().encode(store),
              let string = String(data: data, encoding: .utf8) else { return }
        defaults.set(string, forKey: learnedKey)
    }

    private static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func resolve(
        _ text: String,
        primary: String,
        second: String,
        preferredTarget: String? = nil,
        source: String? = nil,
        reported: String? = nil,
        defaults: UserDefaults = .standard,
        now: Date = Date()
    ) -> Self {
        let sample = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4_000))
        let explicitSource = source.flatMap(nonEmpty)
        let detected = explicitSource
            ?? LanguageDetection.primaryLanguage(in: sample, reported: reported)
            ?? reported.flatMap(nonEmpty)

        if let manual = preferredTarget.flatMap(nonEmpty) {
            let destination = TranslationTarget(manual)
            let matchesManual = (explicitSource ?? detected).map { same($0, manual) } ?? false
            if matchesManual {
                // Traditional text under a Simplified preference still has something to convert.
                if destination.script != nil, destination.display(sample) != sample {
                    return .init(source: detected, target: manual)
                }
                let alternate: String
                if same(manual, primary) {
                    alternate = second
                } else if let detected,
                          let learned = learnedTarget(forSource: detected, defaults: defaults, now: now),
                          !same(learned, manual) {
                    alternate = learned
                } else {
                    alternate = primary
                }
                return .init(source: detected ?? LanguageDetection.languageName(manual).capitalized, target: alternate)
            }
            return .init(source: detected, target: manual)
        }

        let destination = TranslationTarget(primary)
        let matchesPrimary = (explicitSource ?? detected).map { same($0, primary) } ?? false
        if matchesPrimary {
            // Traditional text under a Simplified preference still has something to convert.
            if destination.script != nil, destination.display(sample) != sample {
                return .init(source: detected, target: primary)
            }
            return .init(source: detected ?? LanguageDetection.languageName(primary).capitalized, target: second)
        }

        if let detected,
           let learned = learnedTarget(forSource: detected, defaults: defaults, now: now),
           !same(learned, detected) {
            return .init(source: detected, target: learned)
        }
        return .init(source: detected, target: primary)
    }

    static func same(_ a: String, _ b: String) -> Bool { LanguageDetection.languageName(a) == LanguageDetection.languageName(b) }
}

/// What translates the text and where that happens, in words the interface can show.
struct TranslationEngineSummary: Equatable {
    let model: String
    let provider: String
    let host: String
    let exposure: EndpointExposure

    init(_ route: TextTranslationRoute) {
        if let endpoint = route.endpoint {
            model = endpoint.profile.mtModel
            provider = endpoint.profile.name
            host = endpoint.profile.baseURL.host ?? endpoint.profile.name
            exposure = endpoint.profile.exposure
        } else {
            model = ModelNames.title(route.model.translationName)
            provider = ""; host = ""
            exposure = .thisMac
        }
    }
    static func current(source: String? = nil) -> Self? { (try? TextTranslationRoute.selected(source: source)).map(Self.init) }

    var title: String {
        switch exposure {
        case .thisMac: l("On this Mac", "在此 Mac 上翻译")
        case .network: l("On \(provider)", "由 \(provider) 翻译")
        case .thirdParty: l("Sent to \(host)", "发送至 \(host)")
        }
    }
    var icon: String {
        switch exposure { case .thisMac: "lock.laptopcomputer"; case .network: "network"; case .thirdParty: "arrow.up.forward.circle" }
    }
}

enum ModelNames {
    private static let catalog: [String: String] = {
        guard let url = Bundle.main.url(forResource: "models", withExtension: "json"), let data = try? Data(contentsOf: url),
              let presets = try? JSONDecoder().decode([ModelPreset].self, from: data) else { return [:] }
        return Dictionary(presets.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }()
    /// The catalog's name for a local model folder; imported models keep their folder name.
    static func title(_ storage: String) -> String { catalog[storage] ?? storage }
}
