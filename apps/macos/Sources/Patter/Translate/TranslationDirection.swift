import Foundation
import PatterLanguageKit

/// Text already in the user's language goes to their second language; everything else comes back.
/// One rule serves the quick window, selections, rewriting and the Chrome bubble.
struct TranslationDirection: Equatable {
    /// English name of the detected language, or nil when the text is too short to tell.
    let source: String?
    let target: String

    static let secondKey = "translateSecondLanguage"

    static func primary(_ defaults: UserDefaults = .standard) -> String {
        defaults.string(forKey: "screenTargetLanguage") ?? PatterLanguages.localTarget
    }
    static func second(for primary: String, _ defaults: UserDefaults = .standard) -> String {
        let saved = defaults.string(forKey: secondKey) ?? ""
        if !saved.isEmpty, !same(saved, primary) { return saved }
        return defaultSecond(for: primary)
    }
    static func defaultSecond(for primary: String) -> String {
        guard same(primary, "English") else { return "English" }
        let preferred = Locale.preferredLanguages.lazy.compactMap { identifier -> String? in
            let language = Locale(identifier: identifier).language
            guard let code = language.languageCode?.identifier, code != "en" else { return nil }
            if code == "zh" { return language.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans" }
            return PatterLanguages.english.localizedString(forLanguageCode: code)
        }.first
        return preferred ?? "Spanish"
    }

    static func resolve(_ text: String, primary: String, second: String,
                        source: String? = nil, reported: String? = nil) -> Self {
        let sample = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000))
        let destination = TranslationTarget(primary)
        let detected = source ?? LanguageDetection.dominantName(sample) ?? reported
        let matches = source.map { same($0, primary) } ?? LanguageDetection.isPurelyLanguage(
            primary, detected: detected, text: sample, names: LanguageDetection.names(in: sample, reported: reported))
        if matches {
            // Traditional text under a Simplified preference still has something to convert.
            if destination.script != nil, destination.display(sample) != sample { return .init(source: detected, target: primary) }
            return .init(source: detected ?? LanguageDetection.languageName(primary).capitalized, target: second)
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
