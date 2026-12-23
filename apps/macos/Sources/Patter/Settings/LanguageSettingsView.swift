import PatterLanguageKit
import SwiftUI

/// Where translations go for live captions and for screen or selected text.
struct LanguageSettingsView: View {
    @ObservedObject var state: AppState
    @AppStorage("screenTargetLanguage") private var screenTarget = PatterLanguages.localTarget
    @AppStorage("cohereLanguage") private var cohereLanguage = "auto"
    @AppStorage("cohereClean") private var cohereClean = false
    @AppStorage("cohereWordTimestamps") private var cohereWords = false
    @State private var choosing = false
    @State private var understood = UserDefaults.standard.stringArray(forKey: "understoodLanguages") ?? []

    var body: some View {
        Form {
            Section {
                NativeLanguagePicker(nativeLanguage: $state.nativeLanguage)
                Toggle(isOn: $state.allowNativeLanguageCaptions) {
                    SettingsLabel(
                        title: l("Allow captions for native language", "允许对母语内容产生字幕"),
                        detail: state.allowNativeLanguageCaptions
                            ? l("Native-language speech shows original captions and skips translation.", "母语内容直接显示原文字幕，不再执行翻译。")
                            : l("Speech solely in your native language is hidden and never translated.", "纯母语内容不产生字幕，也不执行翻译。")
                    )
                }
                TranslationLanguagePicker(target: $state.target)
                if !state.target.isEmpty {
                    ReverseTranslationLanguagePicker(primaryTarget: state.target, alternateTarget: $state.alternateTarget)
                    if let alt = state.effectiveAlternateTarget {
                        let primaryTitle = PatterLanguages.title(for: state.target)
                        let altTitle = PatterLanguages.title(for: alt)
                        Text(l(
                            "Bidirectional mode: speech in \(primaryTitle) translates to \(altTitle); other languages translate to \(primaryTitle).",
                            "已开启双向互译：说「\(primaryTitle)」时译为「\(altTitle)」，说其他语言时译为「\(primaryTitle)」。"
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                LabeledContent {
                    Button(summary) { choosing = true }.lineLimit(1)
                        .accessibilityValue(ListFormatter.localizedString(byJoining: names))
                } label: {
                    SettingsLabel(title: l("Languages I understand", "我能听懂的语言"),
                                  detail: l("Speech in these languages is left untranslated.", "这些语言的语音不再翻译。"))
                }
                if !asrUnsupportedSelected.isEmpty {
                    let profile = activeASRProfile
                    let mtSummary = PatterLanguages.activeMTSummary()
                    let unsupportedList = ListFormatter.localizedString(byJoining: asrUnsupportedSelected)
                    Text(l(
                        "Local speech recognition (\(profile.modelName)) supports \(profile.languageCountLabel) languages and does not cover \(unsupportedList) yet; screen and text translation (\(mtSummary.en)) still covers additional languages.",
                        "本地听写（\(profile.modelName)）支持 \(profile.languageCountLabel) 种语言，暂未覆盖 \(unsupportedList)；屏幕与文本翻译（\(mtSummary.zh)）仍支持更多语种。"
                    ))
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                }
            } header: { Text(l("Live captions", "实时字幕")) }
              footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if state.running { RunningNotice() }
                    SettingsFooter(l(activeASRProfile.summaryEn, activeASRProfile.summaryZh))
                }
              }
            .disabled(state.running)
            if CohereTranscription.isModel(ModelLibrary.selectedURL(for: "asr")) {
                Section {
                    Picker(l("Spoken language", "语音语言"), selection: $cohereLanguage) {
                        Text(l("Detect automatically", "自动识别")).tag("auto")
                        ForEach(CohereTranscription.languages, id: \.self) { code in
                            Text(code == "zh" ? l("Mandarin", "普通话") : Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                        }
                    }
                    Toggle(l("Remove filler words and repetitions", "精简语气词与重复内容"), isOn: $cohereClean)
                    Toggle(l("Word timestamps for WebVTT", "为 WebVTT 保留逐词时间戳"), isOn: $cohereWords)
                } header: { Text("Cohere Transcribe 2") }
                  footer: {
                    SettingsFooter(l("Word alignment takes extra time on final captions. Speaker turns use segment timing.",
                                     "逐词对齐会增加定稿耗时。分说话人的字幕使用分段时间。"))
                  }
                .disabled(state.running)
            }
            Section {
                TranslationLanguagePicker(target: $screenTarget, allowOriginal: false)
            } header: { Text(l("Screen and selected text", "屏幕与选中文字")) }
              footer: { SettingsFooter(l("Used by region, full-display and selected-text translation, including the global shortcuts.",
                               "用于框选翻译、全屏快译和选中文字翻译，包括全局快捷键。")) }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $choosing) {
            UnderstoodLanguagesSheet(selection: $understood)
        }
        .onChange(of: understood) { _, value in UserDefaults.standard.set(value, forKey: "understoodLanguages") }
        .onChange(of: state.target) { _, newTarget in
            if newTarget.isEmpty || (!state.alternateTarget.isEmpty
                && LanguageDetection.languageName(newTarget) == LanguageDetection.languageName(state.alternateTarget)) {
                state.alternateTarget = ""
            }
        }
    }

    private var activeASRProfile: PatterLanguages.ASRLanguageProfile {
        let selected = ModelLibrary.selectedURL(for: "asr")
        return PatterLanguages.asrProfile(forSelectedStorage: selected.lastPathComponent, directory: selected)
    }

    private var asrUnsupportedSelected: [String] {
        let profile = activeASRProfile
        var keys = understood
        if !state.nativeLanguage.isEmpty { keys.append(state.nativeLanguage) }
        var seen = Set<String>()
        var unsupported = [String]()
        for key in keys {
            let canonical = LanguageDetection.languageName(key)
            guard !PatterLanguages.isASRSupported(key, profile: profile), seen.insert(canonical).inserted else { continue }
            unsupported.append(PatterLanguages.title(for: key))
        }
        return unsupported
    }

    private var names: [String] { PatterLanguages.choices.filter { understood.contains($0.key) }.map(\.title) }
    private var summary: String {
        guard !names.isEmpty else { return l("Choose…", "选择…") }
        let shown = ListFormatter.localizedString(byJoining: Array(names.prefix(2)))
        return names.count > 2 ? shown + " +\(names.count - 2)" : shown
    }
}

private struct UnderstoodLanguagesSheet: View {
    @Binding var selection: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    /// Captured when the sheet opens so rows don't jump while boxes are checked.
    @State private var pinned = Set<String>()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(l("Languages I understand", "我能听懂的语言")).font(.title3.weight(.semibold))
                Text(l("Patter skips translation when every detected language is one of these.", "当识别出的语言都在此列表中时，Patter 会跳过翻译。"))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(l("Search languages", "搜索语言"), text: $search).textFieldStyle(.plain)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 7))
            List(filtered, id: \.key) { choice in
                Toggle(isOn: Binding(get: { selection.contains(choice.key) }, set: { included in
                    if included { selection.append(choice.key) } else { selection.removeAll { $0 == choice.key } }
                })) {
                    HStack {
                        Text(choice.title)
                        Spacer()
                        if choice.title != choice.key { Text(choice.key).foregroundStyle(.secondary) }
                    }
                }.toggleStyle(.checkbox)
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .overlay {
                if filtered.isEmpty { ContentUnavailableView.search(text: search) }
            }
            HStack {
                Text(selection.isEmpty ? l("None selected", "未选择") : l("\(selection.count) selected", "已选 \(selection.count) 种"))
                    .font(.callout).foregroundStyle(.secondary)
                if !selection.isEmpty { Button(l("Clear", "清除")) { selection.removeAll() }.buttonStyle(.link) }
                Spacer()
                Button(l("Done", "完成")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 380, height: 470)
        .onAppear { pinned = Set(selection) }
    }

    /// Previously chosen languages first so the selection is visible without scrolling.
    private var filtered: [(key: String, title: String)] {
        let matches = PatterLanguages.choices.filter {
            search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || $0.key.localizedCaseInsensitiveContains(search)
        }
        return matches.filter { pinned.contains($0.key) } + matches.filter { !pinned.contains($0.key) }
    }
}
