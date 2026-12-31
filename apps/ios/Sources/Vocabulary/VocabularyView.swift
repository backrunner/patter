import SwiftUI
import UniformTypeIdentifiers

struct VocabularyView: View {
    @Environment(AppModel.self) private var app
    @State private var search = ""
    @State private var filter: Language?
    @State private var adding = false
    @State private var editing: Word?
    @State private var reviewing = false
    @State private var export = false
    @State private var document: TextDocument?
    @State private var now = Date()
    @Environment(\.scenePhase) private var phase

    private var matches: [Word] {
        app.vocabulary.words.filter { ($0.pair.from == filter || filter == nil) && $0.matches(search.trimmed) }
    }
    private var languages: [Language] { Set(app.vocabulary.words.map(\.pair.from)).sorted { $0.title < $1.title } }
    private var due: [Word] { matches.filter { $0.due <= now }.sorted { $0.due < $1.due } }

    var body: some View {
        NavigationStack {
            Group {
                if app.vocabulary.words.isEmpty {
                    ContentUnavailableView {
                        Label(l("Keep words here", "收藏想记住的词"), systemImage: "book.closed")
                    } description: {
                        Text(l("Tap the bookmark on a translation or subtitle to save words with their example sentence.",
                               "点按译文或字幕旁的书签，选词后连同例句一起保存。"))
                    } actions: {
                        Button(l("Add a word", "添加单词"), systemImage: "plus") { adding = true }
                            .jadeButtonStyle()
                    }
                } else if matches.isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    List {
                        if !due.isEmpty {
                            Button { reviewing = true } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "rectangle.stack").font(.title2)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(l("Review", "开始复习")).font(.headline)
                                        Text(l("\(due.count) to review", "还有 \(due.count) 个词待复习")).font(.subheadline)
                                    }
                                    Spacer()
                                    Image(systemName: "arrow.right").font(.body.weight(.semibold))
                                }
                                .padding(.vertical, 7).foregroundStyle(Color.jadeText)
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityIdentifier("words.review")
                        }
                        Section(filter?.title ?? l("All words", "全部词条")) {
                            ForEach(matches) { word in
                                HStack(spacing: 6) {
                                    Button { editing = word } label: {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(word.term).font(.headline).lineLimit(2)
                                            Text(word.meaning).foregroundStyle(.secondary).lineLimit(2)
                                            if !word.context.isEmpty {
                                                Text(word.context).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                            }
                                        }.padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    ListenButton(value: word.term, language: word.pair.from)
                                }
                                .swipeActions {
                                    Button(l("Delete", "删除"), systemImage: "trash", role: .destructive) {
                                        app.vocabulary.remove(word.id)
                                    }
                                }
                                .contextMenu {
                                    Button(l("Edit", "编辑"), systemImage: "pencil") { editing = word }
                                    Button(l("Copy", "复制"), systemImage: "doc.on.doc") { UIPasteboard.general.string = word.term }
                                    ShareLink(item: word.term + "\n" + word.meaning)
                                }
                            }
                        }
                    }.scrollContentBackground(.hidden)
                }
            }
            .background(WorkspaceBackground())
            .navigationTitle(l("Words", "单词本"))
            .searchable(text: $search, prompt: l("Word, example or note", "搜索词条、例句和笔记"))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(l("Add a word", "添加单词"), systemImage: "plus") { adding = true }
                        .accessibilityIdentifier("words.add")
                }
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        if !languages.isEmpty {
                            Picker(l("Language", "语言"), selection: $filter) {
                                Text(l("All languages", "全部语言")).tag(Language?.none)
                                ForEach(languages) { language in Text(language.title).tag(Optional(language)) }
                            }
                        }
                        Button(l("Export CSV", "导出 CSV"), systemImage: "square.and.arrow.up") {
                            document = TextDocument(VocabularyStore.csv(matches))
                            export = true
                        }.disabled(matches.isEmpty)
                        Button(l("Settings", "设置"), systemImage: "gearshape") { app.openSettings() }
                    } label: { Image(systemName: "ellipsis") }.accessibilityLabel(l("More", "更多"))
                }
            }
            .fileExporter(isPresented: $export, document: document, contentType: .commaSeparatedText,
                          defaultFilename: "Patter Words.csv") { result in
                if case .failure(let error) = result { app.issue = error.localizedDescription }
                document = nil
            }
            .sheet(isPresented: $adding) { WordEditor(pair: app.pair) }
            .sheet(item: $editing) { word in WordEditor(pair: word.pair, existing: word) }
            .fullScreenCover(isPresented: $reviewing, onDismiss: { now = Date() }) { ReviewView(words: due) }
            .onChange(of: languages) { _, list in if let filter, !list.contains(filter) { self.filter = nil } }
            .onChange(of: phase) { _, phase in if phase == .active { now = Date() } }
            .task {
                while !Task.isCancelled {
                    now = Date()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
        }
    }
}

private struct ReviewView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var deck: [Word]
    @State private var index = 0
    @State private var revealed = false
    @State private var problem: String?

    init(words: [Word]) { _deck = State(initialValue: words) }

    var body: some View {
        NavigationStack {
            Group {
                if index < deck.count {
                    let word = deck[index]
                    VStack(spacing: 20) {
                        ProgressView(value: Double(index), total: Double(deck.count))
                        ScrollView {
                            VStack(spacing: 18) {
                                Text(word.pair.from.title).font(.subheadline).foregroundStyle(.secondary)
                                Text(word.term).font(.largeTitle.bold()).multilineTextAlignment(.center)
                                if word.pair.from == .japanese && app.settings.furigana { JapaneseReading(text: word.term) }
                                ListenButton(value: word.term, language: word.pair.from)
                                if revealed {
                                    Divider()
                                    Text(word.meaning).font(.title2.weight(.medium)).foregroundStyle(Color.jadeText)
                                    if !word.context.isEmpty {
                                        Text(word.context)
                                        Text(word.translation).foregroundStyle(.secondary)
                                    }
                                    if !word.note.isEmpty { Text(word.note).font(.subheadline).foregroundStyle(.secondary) }
                                }
                            }
                            .frame(maxWidth: .infinity).padding(25).paper()
                        }
                        if let problem { InlineFailure(message: problem) }
                        if revealed {
                            HStack(spacing: 14) {
                                Button { rate(false) } label: {
                                    Text(l("Again", "再练一次")).frame(maxWidth: .infinity)
                                }.glassButtonStyle()
                                Button { rate(true) } label: {
                                    Text(l("Got it", "记住了")).frame(maxWidth: .infinity)
                                }.jadeButtonStyle().accessibilityIdentifier("review.pass")
                            }
                        } else {
                            Button { revealed = true } label: {
                                Text(l("Show translation", "查看译文")).frame(maxWidth: .infinity)
                            }.jadeButtonStyle().accessibilityIdentifier("review.reveal")
                        }
                    }.controlSize(.large).contentColumn().padding(.vertical, 18)
                } else {
                    ContentUnavailableView {
                        Label(l("Review complete", "复习完成"), systemImage: "checkmark.circle")
                    } actions: { Button(l("Done", "完成")) { dismiss() }.jadeButtonStyle() }
                }
            }
            .background(WorkspaceBackground())
            .navigationTitle("\(min(index + 1, deck.count)) / \(deck.count)").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton() } }
            .onDisappear { app.playback.stop() }
        }
    }
    private func rate(_ remembered: Bool) {
        guard index < deck.count else { return }
        app.playback.stop()
        var word = deck[index]
        word.review(remembered: remembered, now: Date())
        do {
            try app.vocabulary.save(word)
            index += 1
            revealed = false
            problem = nil
        } catch { problem = error.localizedDescription }
    }
}
