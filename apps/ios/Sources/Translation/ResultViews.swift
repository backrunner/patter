import SwiftUI
import CoreFoundation

struct StarButton: View {
    @Environment(AppModel.self) private var app
    var entry: Entry
    var body: some View {
        let starred = app.history.starred(entry)
        IconAction(starred ? l("Unfavorite", "取消收藏") : l("Favorite", "收藏"), starred ? "star.fill" : "star", active: starred) {
            app.history.toggle(entry, keep: app.settings.saveHistory)
        }
        .accessibilityIdentifier("result.star")
        .sensoryFeedback(.selection, trigger: starred)
    }
}

struct ResultCard: View {
    @Environment(AppModel.self) private var app
    var text: String
    var language: Language
    var origin: String
    var busy: Bool
    var entry: Entry?
    @State private var expanded = false
    @State private var ruby = true
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Text(language.title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.jadeText)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Text(origin).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                if let entry, !busy {
                    StarButton(entry: entry)
                        .padding(.trailing, -9).padding(.vertical, -10)
                }
            }
            if text.isEmpty {
                Text(l("Translating…", "处理中…")).foregroundStyle(.secondary).font(.title3)
            } else {
                Text(text)
                    .font(.system(.title2, design: .default, weight: .medium))
                    .lineSpacing(5).textSelection(.enabled).accessibilityIdentifier("result.text")
                if ruby && language == .japanese && app.settings.furigana && !busy {
                    JapaneseReading(text: text)
                }
            }
            if !text.isEmpty && !busy {
                HStack(spacing: 1) {
                    ListenButton(value: text, language: language)
                    CopyButton(value: text)
                    if let entry { SaveWordButton(entry: entry) }
                    if language == .japanese, app.settings.furigana {
                        Button { ruby.toggle() } label: {
                            Text("あ").font(.body.bold()).frame(width: 42, height: 44)
                                .foregroundStyle(ruby ? Color.jadeText : Color.secondary)
                        }
                        .accessibilityLabel(l("Pronunciation", "假名注音"))
                    }
                    Spacer(minLength: 0)
                    ShareLink(item: text) {
                        Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                    }.foregroundStyle(.secondary)
                    IconAction(l("Show full screen", "全屏展示"), "arrow.up.left.and.arrow.down.right") { expanded = true }
                }.padding(.horizontal, -9).padding(.bottom, -8)
            }
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.jade.opacity(0.048), in: RoundedRectangle(cornerRadius: 24))
        .paper()
        .fullScreenCover(isPresented: $expanded) {
            PresentationView(text: text, language: language)
        }
    }
}

struct PresentationView: View {
    let text: String
    let language: Language
    @State private var flipped = false
    var body: some View {
        NavigationStack {
            GeometryReader { size in
                ScrollView {
                    Text(text).font(.system(size: text.count > 100 ? 30 : 42, weight: .semibold, design: .rounded))
                        .lineSpacing(10).minimumScaleFactor(0.8).multilineTextAlignment(.center)
                        .padding(22).frame(maxWidth: .infinity, minHeight: size.size.height)
                        .textSelection(.enabled)
                }
                .rotationEffect(.degrees(flipped ? 180 : 0))
            }
            .navigationTitle(language.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton() }
                ToolbarItemGroup(placement: .primaryAction) {
                    ListenButton(value: text, language: language)
                    Button(l("Rotate", "转向对方"), systemImage: "arrow.triangle.2.circlepath") {
                        withAnimation { flipped.toggle() }
                    }
                }
            }
        }
    }
}

/// Use the system Japanese tokenizer locally. No sentence is sent to a model
/// merely to display pronunciation.
enum JapanesePronunciation {
    static func reading(_ text: String) -> String? {
        guard text.range(of: #"[\p{Han}]"#, options: .regularExpression) != nil, text.utf16.count <= 4000 else { return nil }
        let value = text as NSString
        let locale = Locale(identifier: "ja_JP") as CFLocale
        let tokenizer = CFStringTokenizerCreate(nil, text as CFString, CFRangeMake(0, value.length),
                                                 kCFStringTokenizerUnitWord, locale)
        var readings: [String] = []
        while CFStringTokenizerAdvanceToNextToken(tokenizer).rawValue != 0 {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let word = value.substring(with: NSRange(location: range.location, length: range.length))
            if let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
               let kana = latin.applyingTransform(.latinToHiragana, reverse: false), !kana.isEmpty {
                readings.append(kana)
            } else { readings.append(word) }
        }
        return readings.isEmpty ? nil : readings.joined(separator: " ")
    }
}

struct JapaneseReading: View {
    let text: String
    @State private var pronunciation: String?
    var body: some View {
        Group {
            if let pronunciation, !pronunciation.isEmpty {
                Text(pronunciation).font(.subheadline).foregroundStyle(.secondary).textSelection(.enabled)
                    .accessibilityLabel(l("Reading", "假名") + " " + pronunciation)
            } else { Color.clear.frame(height: 0) }
        }
        .task(id: text) {
            let reading = await Task.detached(priority: .utility) { JapanesePronunciation.reading(text) }.value
            if !Task.isCancelled { pronunciation = reading }
        }
    }
}
