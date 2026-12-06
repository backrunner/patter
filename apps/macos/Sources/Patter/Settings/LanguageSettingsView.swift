import SwiftUI

/// Where translations go for live captions and for screen or selected text.
struct LanguageSettingsView: View {
    @ObservedObject var state: AppState
    @AppStorage("screenTargetLanguage") private var screenTarget = PatterLanguages.localTarget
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
                LabeledContent {
                    Button(summary) { choosing = true }.lineLimit(1)
                        .accessibilityValue(ListFormatter.localizedString(byJoining: names))
                } label: {
                    SettingsLabel(title: l("Languages I understand", "我能听懂的语言"),
                                  detail: l("Speech in these languages is left untranslated.", "这些语言的语音不再翻译。"))
                }
            } header: { Text(l("Live captions", "实时字幕")) }
              footer: { if state.running { RunningNotice() } }
            .disabled(state.running)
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
