import AppKit
import PatterLanguageKit
import SwiftUI

enum CaptionLayout: String, CaseIterable, Identifiable {
    case bilingual, translated, original
    var id: Self { self }
    var title: String {
        switch self {
        case .bilingual: l("Bilingual", "双语")
        case .translated: l("Translation", "译文")
        case .original: l("Original", "原文")
        }
    }
}

struct CaptionStyle: DynamicProperty {
    @AppStorage("captionLayout") var layout = CaptionLayout.bilingual
    @AppStorage("captionSize") var size = 20.0
    @AppStorage("captionOpacity") var opacity = 0.78
    @AppStorage("captionLines") var lines = 3
    @AppStorage("captionMaxSources") var maxSources = 4
    @AppStorage("captionCentered") var centered = false
    @AppStorage("captionSourceLabels") var labels = true
    @AppStorage("captionPrevious") var showPrevious = true
    @AppStorage("subtitleLight") var light = false
    @AppStorage("subtitleTypeface") var typeface = SubtitleTypeface.system
    @AppStorage("subtitleShadow") var shadow = false

    /// Every stored appearance preference, including the floating window behavior,
    /// so "Restore Defaults" returns the captions to how Patter first shows them.
    static let storageKeys = ["captionLayout", "captionSize", "captionOpacity", "captionLines", "captionMaxSources", "captionCentered",
                              "captionSourceLabels", "captionPrevious", "subtitleLight", "subtitleTypeface", "subtitleShadow",
                              "captionIdleSeconds", "captionPositionLocked", "captionClickThrough"]
}

enum SubtitleTypeface: String, CaseIterable, Identifiable {
    case system, rounded, monospaced
    var id: Self { self }
    var design: Font.Design {
        switch self { case .system: .default; case .rounded: .rounded; case .monospaced: .monospaced }
    }
    var title: String {
        switch self { case .system: l("System", "系统"); case .rounded: l("Rounded", "圆体"); case .monospaced: l("Monospaced", "等宽") }
    }
}

struct SubtitleText: View {
    let text: String
    let translation: String?
    let budget: Int
    var previous: String? = nil
    var style = CaptionStyle()
    var body: some View {
        let alignment: HorizontalAlignment = style.centered ? .center : .leading
        let ink: Color = style.light ? .black : .white
        let hasTranslation = translation.map { !$0.isEmpty && $0 != text } ?? false
        let bilingual = style.layout == .bilingual && hasTranslation && budget >= 2
        return VStack(alignment: alignment, spacing: 2) {
            if bilingual {
                Text(text).font(.system(size: style.size * 0.77, design: style.typeface.design)).foregroundStyle(ink.opacity(0.85)).lineLimit(1)
            } else if style.showPrevious, budget >= 3, let previous {
                Text(previous).font(.system(size: style.size * 0.77, design: style.typeface.design)).foregroundStyle(ink.opacity(0.72)).lineLimit(1)
            }
            Text(style.layout == .original || !hasTranslation ? text : (translation ?? text))
                .font(.system(size: style.size, weight: .semibold, design: style.typeface.design)).foregroundStyle(ink)
                .lineLimit(max(1, budget - (bilingual || (style.showPrevious && previous != nil && budget >= 3) ? 1 : 0)))
        }
        .multilineTextAlignment(style.centered ? .center : .leading)
        .shadow(color: style.shadow ? (style.light ? .white : .black) : .clear, radius: 1.2)
        .frame(maxWidth: .infinity, alignment: style.centered ? .center : .leading)
    }
}

enum PatterLanguages {
    static let codes = ["en","zh","zh-Hans","zh-Hant","ja","ko","es","fr","de","it","pt","ru","nl","pl","uk","vi","th","ar","hi","id","tr","sv","da","fi","el","he","ro","cs","hu","ms","fa","fil","bn","ta","ur"]
    static let english = Locale(identifier: "en")
    static let targets: [(key: String, title: String)] = codes.compactMap { code in
        if code == "zh-Hans" { return (code, "简体中文") }
        if code == "zh-Hant" { return (code, "繁體中文") }
        guard let key = english.localizedString(forLanguageCode: code) else { return nil }
        return (key, Locale(identifier: code).localizedString(forLanguageCode: code)?.localizedCapitalized ?? key)
    }
    static let choices = targets.filter { !$0.key.hasPrefix("zh-") }
    static var localTarget: String {
        let identifier = Locale.preferredLanguages.first ?? "en"
        let language = Locale(identifier: identifier).language
        let code = language.languageCode?.identifier ?? "en"
        if code == "zh" { return language.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans" }
        return english.localizedString(forLanguageCode: code) ?? "English"
    }
    static func title(for key: String) -> String {
        targets.first(where: { $0.key == key })?.title ?? key
    }
    static var effectiveNativeLanguage: String {
        let stored = UserDefaults.standard.string(forKey: "nativeLanguage")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? localTarget : stored
    }
    struct ASRLanguageProfile {
        let modelName: String
        let languageCountLabel: String
        let supportedLanguages: Set<String>? // nil => broad 50+ language coverage
        let summaryEn: String
        let summaryZh: String
    }

    static let asrSupportedLanguages: Set<String> = [
        "chinese", "english", "cantonese", "arabic", "german", "french", "spanish",
        "portuguese", "indonesian", "italian", "korean", "russian", "thai", "vietnamese",
        "japanese", "turkish", "hindi", "malay", "dutch", "swedish", "danish", "finnish",
        "polish", "czech", "filipino", "persian", "greek", "romanian", "hungarian", "macedonian",
    ]
    static let voxtralSupportedLanguages: Set<String> = [
        "english", "chinese", "hindi", "spanish", "arabic", "french", "portuguese",
        "russian", "german", "japanese", "korean", "italian", "dutch",
    ]
    static let vibeVoiceStreamingSupportedLanguages: Set<String> = [
        "chinese", "english", "french", "german", "italian", "japanese", "korean",
        "portuguese", "russian", "spanish",
    ]

    static func asrProfile(forSelectedStorage id: String) -> ASRLanguageProfile {
        let lower = id.lowercased()
        if lower.contains("voxtral") {
            return ASRLanguageProfile(
                modelName: "Voxtral-Mini-4B-Realtime",
                languageCountLabel: "13",
                supportedLanguages: voxtralSupportedLanguages,
                summaryEn: "Local transcription (Voxtral Realtime) streams 13 languages natively; translation (Hy-MT3) supports 102 target languages.",
                summaryZh: "本地听写（Voxtral Realtime）原生流式支持 13 种语言自动切换；翻译（Hy-MT3）支持 102 种目标语言。"
            )
        }
        if lower.contains("vibevoice-asr-streaming") || lower.contains("vibevoice_asr_streaming") {
            return ASRLanguageProfile(
                modelName: "VibeVoice-ASR-Streaming",
                languageCountLabel: "10",
                supportedLanguages: vibeVoiceStreamingSupportedLanguages,
                summaryEn: "Local transcription (VibeVoice Streaming) supports 10 major languages; translation (Hy-MT3) supports 102 target languages.",
                summaryZh: "本地听写（VibeVoice 流式版）支持中英日韩法德西意葡俄 10 种主流语言；翻译（Hy-MT3）支持 102 种目标语言。"
            )
        }
        if lower.contains("vibevoice") {
            return ASRLanguageProfile(
                modelName: "VibeVoice-ASR",
                languageCountLabel: "50+",
                supportedLanguages: nil,
                summaryEn: "Local transcription (VibeVoice-ASR) supports 50+ languages with automatic switching; translation (Hy-MT3) supports 102 target languages.",
                summaryZh: "本地听写（VibeVoice-ASR）支持 50+ 种语言自动识别与切换；翻译（Hy-MT3）支持 102 种目标语言。"
            )
        }
        return ASRLanguageProfile(
            modelName: "Qwen3-ASR",
            languageCountLabel: "30",
            supportedLanguages: asrSupportedLanguages,
            summaryEn: "Local transcription (Qwen3-ASR) automatically detects and switches across 30 languages; translation (Hy-MT3) supports 102 target languages.",
            summaryZh: "本地听写（Qwen3-ASR）支持 30 种语言自动识别与切换；翻译（Hy-MT3）支持 102 种目标语言。"
        )
    }

    static func isASRSupported(_ key: String, profile: ASRLanguageProfile? = nil) -> Bool {
        let canonical = LanguageDetection.languageName(key)
        if let profile {
            guard let supported = profile.supportedLanguages else { return true }
            return supported.contains(canonical)
        }
        return asrSupportedLanguages.contains(canonical)
    }
    static var allowNativeLanguageCaptions: Bool {
        (UserDefaults.standard.object(forKey: "allowNativeLanguageCaptions") as? Bool) ?? true
    }
}

struct ReverseTranslationLanguagePicker: View {
    let primaryTarget: String
    @Binding var alternateTarget: String
    var body: some View {
        let primaryCanonical = LanguageDetection.languageName(primaryTarget)
        let options = PatterLanguages.targets.filter {
            LanguageDetection.languageName($0.key) != primaryCanonical
        }
        Picker(l("Reverse translation", "双向互译"), selection: $alternateTarget) {
            Text(l("Off", "关闭")).tag("")
            Divider()
            ForEach(options, id: \.key) { choice in Text(choice.title).tag(choice.key) }
            if !alternateTarget.isEmpty
                && LanguageDetection.languageName(alternateTarget) != primaryCanonical
                && !options.contains(where: { $0.key == alternateTarget }) {
                Text(alternateTarget).tag(alternateTarget)
            }
        }
    }
}

struct NativeLanguagePicker: View {
    @Binding var nativeLanguage: String
    var body: some View {
        let systemTitle = PatterLanguages.title(for: PatterLanguages.localTarget)
        Picker(l("Native language", "母语"), selection: $nativeLanguage) {
            Text(l("System language (\(systemTitle))", "跟随系统（\(systemTitle)）")).tag("")
            Divider()
            ForEach(PatterLanguages.targets, id: \.key) { choice in Text(choice.title).tag(choice.key) }
            if !nativeLanguage.isEmpty && !PatterLanguages.targets.contains(where: { $0.key == nativeLanguage }) {
                Text(nativeLanguage).tag(nativeLanguage)
            }
        }
    }
}

struct TranslationLanguagePicker: View {
    @Binding var target: String
    var allowOriginal = true
    var body: some View {
        Picker(l("Translate to", "翻译为"), selection: $target) {
            if allowOriginal { Text(l("Original only", "仅原文")).tag("") }
            ForEach(PatterLanguages.targets, id: \.key) { choice in Text(choice.title).tag(choice.key) }
            if !target.isEmpty && !PatterLanguages.targets.contains(where: { $0.key == target }) { Text(target).tag(target) }
        }
    }
}
