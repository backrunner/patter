import SwiftUI

struct ConversationView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @State private var session = LiveSession()
    @State private var faceToFace = false
    @State private var pair = LanguagePair()
    @State private var initialized = false
    @State private var selected: Entry?
    @State private var confirm = false
    @State private var format: TranscriptFormat?

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if faceToFace {
                    face(language: pair.to, upsideDown: true)
                    Divider().padding(.horizontal, 28)
                    face(language: pair.from, upsideDown: false)
                } else {
                    LanguageBar(pair: $pair).contentColumn().disabled(session.active)
                    if session.turns.isEmpty && session.draft.isEmpty {
                        empty
                    } else { timeline }
                }
                if let problem = session.failure {
                    InlineFailure(message: problem, retry: {
                        session.start(app, pair: session.direction)
                    }, settings: { app.openSettings(session.failureSettings) }).contentColumn()
                }
                if let problem = session.translationFailure {
                    InlineFailure(message: problem, retry: session.active ? nil : { session.retry(app) },
                                  settings: session.active ? nil : { app.openSettings(.text) }).contentColumn()
                }
                if session.active { recording.contentColumn() }
                else if !faceToFace {
                    GlassGroup {
                        HStack(spacing: 14) {
                            microphone(pair, prominent: true)
                            microphone(pair.reversed, prominent: false)
                        }.contentColumn()
                    }
                }
            }
            .padding(.top, 8).padding(.bottom, 12)
            .background(WorkspaceBackground())
            .navigationTitle(l("Conversation", "对话")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(faceToFace ? l("Transcript", "对话列表") : l("Face to face", "面对面"),
                           systemImage: faceToFace ? "list.bullet" : "person.2") { faceToFace.toggle() }
                        .accessibilityIdentifier("live.face")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if !session.turns.isEmpty {
                            SubtitleActions(format: $format)
                            Button(l("Clear conversation", "清除对话"), systemImage: "trash", role: .destructive) { confirm = true }
                        }
                        Button(l("Speech settings", "语音识别设置"), systemImage: "mic") { app.openSettings(.speech) }
                        Button(l("Translation settings", "翻译设置"), systemImage: "translate") { app.openSettings(.text) }
                    } label: { Image(systemName: "ellipsis") }.disabled(session.active)
                    .accessibilityLabel(l("More", "更多"))
                }
            }
            .subtitleExporter(format: $format, entries: session.turns)
            .confirmationDialog(l("Clear this conversation?", "清除当前对话？"), isPresented: $confirm, titleVisibility: .visible) {
                Button(l("Clear", "清除"), role: .destructive) { session.clear() }
            }
            .onAppear { if !initialized { pair = app.pair; initialized = true } }
            .onDisappear { session.cancel() }
            .onChange(of: phase) { _, value in if value == .background { session.cancel() } }
            .onChange(of: app.tab) { _, tab in if tab != .conversation { session.cancel() } }
            .onChange(of: app.showSettings) { _, open in if open { session.cancel() } }
            .sheet(item: $selected) { entry in EntryDetail(entry: entry) { app.display(entry) } }
        }
    }

    private var empty: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            if session.phase == .listening { VoiceLevel(power: session.level) }
            else {
                Image(systemName: "waveform").font(.system(size: 46, weight: .medium)).foregroundStyle(Color.jadeText)
            }
            if session.failure == nil {
                Text(session.active ? l("Listening…", "正在听…") : l("Tap a language to speak", "点按下方语言开始说话"))
                    .font(.title3.weight(.medium))
                Text(session.active && !session.supportsDrafts
                     ? l("Translation appears after a pause.", "停顿后会显示翻译。")
                     : l("Tap stop when it’s the other person’s turn.", "换人时，点按停止，再选择对方的语言。"))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .multilineTextAlignment(.center).contentColumn()
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(session.turns) { entry in
                        let mine = entry.pair.from == pair.from
                        Button { if !session.active { selected = entry } } label: {
                            bubble(entry.source, translation: entry.result, pair: entry.pair, mine: mine,
                                   waiting: session.translating.contains(entry.id))
                        }.buttonStyle(.plain)
                    }
                    if !session.draft.isEmpty {
                        bubble(session.draft, translation: session.draftTranslation, pair: session.direction,
                               mine: session.direction.from == pair.from, waiting: true)
                        .opacity(0.8)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }.contentColumn().padding(.vertical, 6)
            }
            .onChange(of: session.turns.last?.result) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.turns.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.draft) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    private func bubble(_ original: String, translation: String, pair: LanguagePair, mine: Bool, waiting: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Text(pair.from.short).font(.caption.weight(.medium)).foregroundStyle(Color.jadeText)
                if waiting { ProgressView().controlSize(.mini) }
            }
            Text(original).font(.subheadline).foregroundStyle(.secondary)
            if !translation.isEmpty { Text(translation).font(.title3.weight(.medium)) }
        }
        .multilineTextAlignment(.leading)
        .padding(17)
        .background(mine ? Color.jade.opacity(0.075) : .clear, in: RoundedRectangle(cornerRadius: 22))
        .paper(22)
        .padding(mine ? .leading : .trailing, 24).frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .contentShape(Rectangle())
    }

    private func face(language: Language, upsideDown: Bool) -> some View {
        let last = session.turns.last
        let live = !session.draft.isEmpty
        let source = live ? session.direction.from == language : last?.pair.from == language
        let value = live ? (source ? session.draft : session.draftTranslation) : (source ? last?.source : last?.result) ?? ""
        return VStack(spacing: 10) {
            ScrollView {
                Text(value.isEmpty ? language.title : value)
                    .font(.system(.title, design: .rounded, weight: .medium)).multilineTextAlignment(.center)
                    .foregroundStyle(value.isEmpty ? Color.secondary : Color.primary)
                    .frame(maxWidth: .infinity).padding(8)
            }.defaultScrollAnchor(.center, for: .alignment)
            if !session.active {
                HStack {
                    if !value.isEmpty { ListenButton(value: value, language: language) }
                    microphone(upsideDown ? pair.reversed : pair, prominent: !upsideDown)
                }
            }
        }.contentColumn().rotationEffect(.degrees(upsideDown ? 180 : 0))
    }

    private func microphone(_ direction: LanguagePair, prominent: Bool) -> some View {
        Button { session.start(app, pair: direction) } label: {
            Label(direction.from.short, systemImage: "mic.fill")
                .font(.headline).lineLimit(1).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 40)
        }
        .jadeButtonStyle(prominent: prominent)
        .accessibilityIdentifier(prominent ? "live.start" : "live.reverse")
    }

    private var recording: some View {
        HStack(spacing: 13) {
            if session.phase == .listening {
                Image(systemName: "waveform").foregroundStyle(Color.jadeText)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: session.level > 0.1)
            } else { ProgressView().controlSize(.small) }
            Text(session.phase == .preparing ? l("Preparing…", "正在准备…") :
                    session.phase == .finishing ? l("Finishing…", "正在完成…") : session.direction.from.short)
                .lineLimit(1)
            Text(TranscriptFormat.time(session.elapsed)).monospacedDigit().foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button {
                if session.phase == .listening { session.finish() } else { session.cancel() }
            } label: {
                Image(systemName: session.phase == .listening ? "stop.fill" : "xmark")
                    .frame(width: 25, height: 32)
            }
            .buttonBorderShape(.circle).tint(.red).glassButtonStyle(prominent: true)
            .accessibilityLabel(session.phase == .listening ? l("Stop", "停止") : l("Cancel", "取消"))
            .accessibilityIdentifier("live.stop")
        }
        .padding(.leading, 19).padding(.trailing, 6).padding(.vertical, 6).glassSurface(in: Capsule())
    }
}
