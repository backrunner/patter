import PatterLanguageKit
import SwiftUI

/// Languages for text, for live captions, and the ones that need no translation.
struct LanguageSettingsView: View {
    @ObservedObject var state: AppState
    @AppStorage("screenTargetLanguage") private var screenTarget = PatterLanguages.localTarget
    @AppStorage(TranslationDirection.secondKey) private var second = ""
    @AppStorage(TranslationDirection.learnedKey) private var learned = ""
    @AppStorage("cohereLanguage") private var cohereLanguage = "auto"
    @AppStorage("cohereClean") private var cohereClean = false
    @AppStorage("cohereWordTimestamps") private var cohereWords = false
    @State private var choosing = false
    @State private var understood = UserDefaults.standard.stringArray(forKey: "understoodLanguages") ?? []

    var body: some View {
        Form {
            Section {
                TranslationLanguagePicker(target: $screenTarget, allowOriginal: false)
                Picker(selection: $second) {
                    let _ = learned
                    Text(l("Automatic", "自动") + " · " + PatterLanguages.title(for: TranslationDirection.defaultSecond(for: screenTarget))).tag("")
                    Divider()
                    ForEach(PatterLanguages.targets.filter { LanguageDetection.languageName($0.key) != LanguageDetection.languageName(screenTarget) }, id: \.key) {
                        Text($0.title).tag($0.key)
                    }
                } label: {
                    SettingsLabel(title: l("Second language", "第二语言"),
                                  detail: l("Text already in the language above is translated to this one.", "已是上述语言的文字会译为此语言。"))
                }
            } header: { Text(l("Text", "文字")) }
              footer: { SettingsFooter(l("For typed and selected text, web pages and screen translation.", "用于输入和选中的文字、网页以及屏幕翻译。")) }
            Section {
                if state.running { RunningNotice(inset: false) }
                TranslationLanguagePicker(target: $state.target)
                if !state.target.isEmpty {
                    ReverseTranslationLanguagePicker(primaryTarget: state.target, alternateTarget: $state.alternateTarget)
                    if let alt = state.effectiveAlternateTarget {
                        let primaryTitle = PatterLanguages.title(for: state.target), altTitle = PatterLanguages.title(for: alt)
                        Text(l("\(primaryTitle) is translated to \(altTitle), and everything else to \(primaryTitle).",
                               "\(primaryTitle)译为\(altTitle)，其他语言译为\(primaryTitle)。"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: { Text(l("Live captions", "实时字幕")) }
              footer: { SettingsFooter(l("\(activeASRProfile.modelName) recognizes \(activeASRProfile.languageCountLabel) spoken languages. You can switch models under Models.",
                                       "\(activeASRProfile.modelName) 可识别 \(activeASRProfile.languageCountLabel) 种语言的语音，可在「模型」页更换。")) }
            .disabled(state.running)
            Section {
                NativeLanguagePicker(nativeLanguage: $state.nativeLanguage)
                Toggle(isOn: $state.allowNativeLanguageCaptions) {
                    SettingsLabel(title: l("Caption speech in my native language", "为母语内容显示字幕"),
                                  detail: state.allowNativeLanguageCaptions
                                    ? l("Shown in the original, without translation.", "直接显示原文，不翻译。")
                                    : l("Hidden, and never translated.", "不显示，也不翻译。"))
                }
                LabeledContent {
                    Button(summary) { choosing = true }.lineLimit(1)
                        .accessibilityValue(ListFormatter.localizedString(byJoining: names))
                } label: {
                    SettingsLabel(title: l("Other languages I understand", "我能听懂的其他语言"),
                                  detail: l("Captioned in the original, without translation.", "只显示原文字幕，不翻译。"))
                }
                if !asrUnsupportedSelected.isEmpty {
                    let profile = activeASRProfile
                    let list = ListFormatter.localizedString(byJoining: asrUnsupportedSelected)
                    Label(l("\(profile.modelName) can't transcribe \(list). Text in it can still be translated.",
                            "\(profile.modelName) 无法听写\(list)，但仍可翻译其文字。"), systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            } header: { Text(l("Speech you understand", "你能听懂的语音")) }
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
        }
        .formStyle(.grouped)
        .sheet(isPresented: $choosing) {
            UnderstoodLanguagesSheet(selection: $understood)
        }
        .onChange(of: understood) { _, value in UserDefaults.standard.set(value, forKey: "understoodLanguages") }
        .onChange(of: second) { _, _ in TranslationDirection.clearLearnedTargets(forSource: screenTarget) }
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
                Text(l("Other languages I understand", "我能听懂的其他语言")).font(.title3.weight(.semibold))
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
                if !selection.isEmpty { Button(l("Clear", "清除")) { selection.removeAll() }.buttonStyle(PatterLinkStyle()) }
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
