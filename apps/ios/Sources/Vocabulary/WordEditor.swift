import SwiftUI

struct SaveWordButton: View {
    @Environment(AppModel.self) private var app
    let entry: Entry
    @State private var open = false
    var body: some View {
        let saved = app.vocabulary.existing(entry.source, pair: entry.pair) != nil
        IconAction(saved ? l("Edit in Words", "编辑单词") : l("Add to Words", "加入单词本"),
                   saved ? "bookmark.fill" : "bookmark", active: saved) {
            app.playback.stop()
            open = true
        }
        .accessibilityIdentifier("word.save")
        .sheet(isPresented: $open) {
            WordEditor(pair: entry.pair, entry: entry, existing: app.vocabulary.existing(entry.source, pair: entry.pair))
        }
    }
}

struct WordEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    private let entry: Entry?
    private let editing: Bool
    @State private var word: Word
    @State private var reversed = false
    @State private var problem: String?
    @State private var task: Task<Void, Never>?
    @State private var tokens = [String]()
    @State private var revision = UUID()
    @FocusState private var focus: Field?
    private enum Field { case term, meaning, note }

    init(pair: LanguagePair, entry: Entry? = nil, existing: Word? = nil) {
        self.entry = entry
        editing = existing != nil && entry == nil
        _word = State(initialValue: existing ?? Word(pair: pair, term: entry?.source ?? "", meaning: entry?.result ?? ""))
    }

    private var original: String { (reversed ? entry?.result : entry?.source) ?? "" }
    private var translation: String { (reversed ? entry?.source : entry?.result) ?? "" }
    private var duplicate: Word? { app.vocabulary.existing(word.term, pair: word.pair) }
    private var canSave: Bool { !word.term.trimmed.isEmpty && !word.meaning.trimmed.isEmpty && task == nil }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let entry {
                        Picker(l("Choose words from", "选词范围"), selection: $reversed) {
                            Text(entry.pair.from.short).tag(false)
                            Text(entry.pair.to.short).tag(true)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: reversed) { _, reverse in
                            word.pair = reverse ? entry.pair.reversed : entry.pair
                            select(original)
                        }
                        if tokens.count > 1 {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    chip(l("Sentence", "整句"), text: original)
                                    ForEach(tokens, id: \.self) { token in chip(token, text: token) }
                                }.padding(.vertical, 3)
                            }
                        }
                    } else {
                        LanguageBar(pair: Binding(get: { word.pair }, set: { pair in
                            cancel()
                            if pair == word.pair.reversed {
                                (word.term, word.meaning) = (word.meaning, word.term)
                                (word.context, word.translation) = (word.translation, word.context)
                            }
                            if editing { word.pair = pair }
                            else { word = app.vocabulary.draft(word, for: word.term, pair: pair) }
                        }))
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(word.pair.from.title).font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                            if !word.term.trimmed.isEmpty { ListenButton(value: word.term, language: word.pair.from) }
                        }.frame(minHeight: 42)
                        TextField(l("Word or phrase", "单词或短语"), text: Binding(get: { word.term }, set: { text in
                            cancel()
                            if editing { word.term = text; return }
                            let changed = word.key != Word.key(text)
                            word = app.vocabulary.draft(word, for: text, pair: word.pair)
                            if entry != nil && changed {
                                word.meaning = ""
                                setContext()
                            }
                        }), axis: .vertical)
                        .font(.title2.weight(.medium)).focused($focus, equals: .term)
                        .accessibilityIdentifier("word.term")
                        if word.pair.from == .japanese && app.settings.furigana { JapaneseReading(text: word.term) }
                        Divider().padding(.vertical, 5)
                        HStack {
                            Text(word.pair.to.title).font(.subheadline).foregroundStyle(.secondary)
                            Spacer()
                            if task != nil {
                                ProgressView().controlSize(.small)
                                Button(l("Cancel", "取消")) { cancel() }
                            } else {
                                Button(l("Translate", "翻译"), systemImage: "translate") { lookup() }
                                    .disabled(word.term.trimmed.isEmpty).accessibilityIdentifier("word.lookup")
                            }
                        }.font(.subheadline).tint(Color.jadeText)
                        TextField(l("Translation", "译文"), text: Binding(get: { word.meaning }, set: { cancel(); word.meaning = $0 }),
                                  axis: .vertical)
                            .font(.title3).lineLimit(2...8).focused($focus, equals: .meaning)
                            .accessibilityIdentifier("word.meaning")
                    }
                    .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 18).paper()
                    if let problem {
                        InlineFailure(message: problem, retry: word.term.trimmed.isEmpty ? nil : { lookup() })
                    }
                    if !editing, let duplicate, duplicate.id != word.id {
                        Button(l("Already saved · Load existing word", "已收录，查看已保存的词条")) {
                            cancel()
                            word = duplicate
                        }.font(.subheadline)
                    }
                    if !word.context.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(word.context).font(.body)
                            if !word.translation.isEmpty { Text(word.translation).foregroundStyle(.secondary).font(.subheadline) }
                        }.padding(.horizontal, 6)
                    }
                    TextField(l("Note (optional)", "添加笔记（可选）"), text: $word.note, axis: .vertical)
                        .focused($focus, equals: .note).lineLimit(2...6).padding(18).paper(18)
                        .accessibilityIdentifier("word.note")
                }.contentColumn().padding(.vertical, 14)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(WorkspaceBackground())
            .navigationTitle(editing || duplicate?.id == word.id ? l("Edit word", "编辑词条") : l("Add to Words", "加入单词本"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton() }
                ToolbarItem(placement: .confirmationAction) {
                    Button(l("Save", "保存")) {
                        do { try app.vocabulary.save(word); dismiss() }
                        catch { problem = error.localizedDescription }
                    }.disabled(!canSave).accessibilityIdentifier("word.commit")
                }
            }
            .task(id: reversed) {
                guard entry != nil else { return }
                let source = original, language = word.pair.from
                let values = await Task.detached { Word.tokens(source, language: language) }.value
                if !Task.isCancelled { tokens = values }
            }
            .onDisappear { cancel(); app.playback.stop() }
        }
    }

    private func chip(_ label: String, text: String) -> some View {
        let selected = word.term == text
        return Button { select(text) } label: {
            Text(label).font(.subheadline.weight(.medium))
                .foregroundStyle(selected ? Color.white : Color.primary)
                .padding(.horizontal, 15).padding(.vertical, 9)
                .background(selected ? Color.jade : Color.paper, in: Capsule())
        }.buttonStyle(.plain)
    }

    private func select(_ term: String) {
        cancel()
        let pair = word.pair
        word = app.vocabulary.existing(term, pair: pair) ?? Word(pair: pair, term: term, meaning: original == term ? translation : "")
        if word.context.isEmpty { setContext() }
        if word.meaning.isEmpty { lookup() }
    }

    private func setContext() {
        word.context = original == word.term ? "" : original
        word.translation = word.context.isEmpty ? "" : translation
    }

    private func cancel() {
        task?.cancel()
        task = nil
        revision = UUID()
        problem = nil
    }

    private func lookup() {
        focus = nil
        cancel()
        let version = revision, pair = word.pair, source = word.term.trimmed, context = word.context
        task = Task {
            defer { if revision == version { task = nil } }
            do {
                let value = try await app.service.perform(source, pair: pair, using: app.settings,
                                                          context: context.isEmpty ? nil : context)
                if revision == version { word.meaning = value }
            } catch {
                if !Task.isCancelled, version == revision { problem = error.localizedDescription }
            }
        }
    }
}
