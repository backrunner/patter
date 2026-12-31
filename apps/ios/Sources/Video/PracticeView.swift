import AVKit
import SwiftUI

struct PracticeView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @Bindable var study: StudySession
    let load: (VideoImport) -> Void
    let close: () -> Void
    @State private var voice = ShadowRecording()
    @State private var practice = false
    @State private var format: TranscriptFormat?
    @State private var hideTranslation = false
    @State private var editingPair = false
    @State private var saving = false
    @State private var nextPair: LanguagePair?
    @State private var confirm = false
    @State private var detail: Entry?
    @State private var correction: LineCorrection?

    private var player: PracticePlayer { study.player }

    var body: some View {
        GeometryReader { size in
            let wide = !player.audioOnly && size.size.width >= 614 && size.size.width > size.size.height
            let layout = wide ? AnyLayout(HStackLayout(spacing: 14)) : AnyLayout(VStackLayout(spacing: 10))
            layout {
                if player.loaded {
                    VStack(spacing: 7) {
                        if player.audioOnly {
                            AudioTimeline(study: study, stopVoice: { app.playback.stop() })
                                .disabled(voice.state != .idle)
                                .contentColumn()
                        } else {
                            playbackView
                                .frame(height: wide ? max(200, min(size.size.height - 100, size.size.width * 0.29)) :
                                        max(200, min(size.size.height * 0.32, size.size.width * 9 / 16)))
                        }
                        if let issue = player.issue, player.video == nil {
                            Text(issue).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                        } else if player.needsPlayerTap && player.issue == nil {
                            Text(l("Tap Play inside the YouTube player.", "请点按 YouTube 画面中的播放按钮。"))
                                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                        }
                    }
                    .frame(width: wide ? size.size.width * 0.5 : nil)
                }
                VStack(spacing: 10) {
                    if let status = study.status {
                        HStack(spacing: 10) {
                            if let fraction = study.fraction {
                                ProgressView(value: fraction).frame(maxWidth: 80)
                            } else { ProgressView().controlSize(.small) }
                            Text(status).font(.footnote).foregroundStyle(.secondary)
                            Spacer()
                            Button(l("Stop", "停止")) { study.cancel() }.font(.subheadline)
                        }.contentColumn()
                    }
                    if let problem = study.problem {
                        InlineFailure(message: problem, retry: study.failedAt == .open ? nil : { study.resume(app) },
                                      settings: study.failedAt.settings.map { page in { app.openSettings(page) } })
                            .contentColumn()
                    } else if !study.busy && (study.needsTranscription || study.needsTranslation) {
                        Button(study.needsTranscription ? l("Resume transcription", "继续转写") : l("Translate subtitles", "翻译字幕"),
                               systemImage: "play.fill") { study.resume(app) }.glassButtonStyle()
                    }
                    if study.rows.isEmpty { empty }
                    else if practice, let current = study.current {
                        ShadowPanel(entry: current, hideTranslation: hideTranslation, recording: voice, stopSource: stopSource)
                    } else { captions }
                    if study.current != nil { transport }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.bottom, 8)
        }
        .background(WorkspaceBackground())
        .navigationTitle(study.name.isEmpty ? l("Practice", "跟读") : study.name)
        .navigationBarTitleDisplayMode(.inline).toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(study.pair.from.short + " → " + study.pair.to.short, systemImage: "translate") {
                        stopSource()
                        editingPair = true
                    }.disabled(study.busy)
                    if !study.rows.isEmpty {
                        Toggle(l("Hide translations", "隐藏译文"), systemImage: "eye.slash", isOn: $hideTranslation)
                        if let current = study.current {
                            editButton(current, title: l("Edit current line", "校对当前句"))
                        }
                        Button(l("Save practice", "保存练习"), systemImage: "square.and.arrow.down") {
                            stopSource()
                            saving = true
                        }.disabled(study.busy).accessibilityIdentifier("lesson.save")
                        SubtitleActions(format: $format)
                        if player.video == nil && !study.needsTranscription {
                            Menu(l("Attach media", "关联音视频"), systemImage: "paperclip") {
                                Button(l("Photo library", "相册视频"), systemImage: "photo") { load(.playbackLibrary) }
                                Button(l("Choose from Files", "从「文件」选择"), systemImage: "folder") { load(.playbackFile) }
                            }.disabled(study.busy)
                        }
                    }
                    if player.loaded { captionSources }
                    if let video = player.video {
                        Link(l("Open in YouTube", "在 YouTube 中打开"),
                             destination: video.playbackURL(at: study.current?.start ?? player.time))
                    }
                    Divider()
                    Button(l("Settings", "设置"), systemImage: "gearshape") { stopSource(); app.openSettings() }
                    Button(l("Close session", "结束本次练习"), systemImage: "xmark.circle", role: .destructive) {
                        stopSource()
                        confirm = true
                    }
                } label: { Image(systemName: "ellipsis") }
                .accessibilityLabel(l("More", "更多")).accessibilityIdentifier("practice.more")
                .disabled(voice.state != .idle)
            }
        }
        .confirmationDialog(l("Close this session?", "结束本次练习？"), isPresented: $confirm, titleVisibility: .visible) {
            Button(l("Close session", "结束练习"), role: .destructive) { voice.discard(); close() }
        } message: { Text(l("Unsaved changes and recordings will be lost.", "未保存的修改和跟读录音将被清除。")) }
        .subtitleExporter(format: $format, entries: study.rows)
        .sheet(isPresented: $saving) { SavePracticeView(study: study) }
        .sheet(isPresented: $editingPair, onDismiss: {
            if let nextPair { study.change(nextPair, app: app) }
            nextPair = nil
        }) {
            VideoLanguages(pair: study.pair) { nextPair = $0 }
        }
        .sheet(item: $detail) { entry in EntryDetail(entry: entry, correction: study.correction(for: entry)) }
        .sheet(item: $correction) { target in
            NavigationStack {
                LineEditor(target) { correction = nil }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton() } }
            }
        }
        .onChange(of: player.playing) { _, playing in if playing && voice.state != .idle { voice.stop() } }
        .onChange(of: study.current?.id) { _, _ in voice.discard() }
        .onChange(of: study.current?.source) { _, _ in voice.comparison = nil }
        .onChange(of: phase) { _, state in if state == .background { stopSource(); voice.discard() } }
        .onChange(of: app.showSettings) { _, opened in if opened { stopSource(); voice.stop() } }
        .onDisappear { stopSource(); voice.discard() }
    }

    @ViewBuilder private var playbackView: some View {
        if let video = player.video {
            if let issue = player.issue {
                VStack(spacing: 12) {
                    Image(systemName: "play.rectangle").font(.title).foregroundStyle(.secondary)
                    Text(issue).font(.subheadline).multilineTextAlignment(.center)
                    HStack(spacing: 14) {
                        Button(l("Reload", "重新载入"), systemImage: "arrow.clockwise") {
                            stopSource()
                            player.retryYouTube(at: study.current?.start)
                        }.glassButtonStyle().accessibilityIdentifier("video.reload")
                        Link(destination: video.playbackURL(at: study.current?.start ?? player.time)) {
                            Label("YouTube", systemImage: "arrow.up.right")
                        }.jadeButtonStyle().accessibilityIdentifier("video.external")
                    }
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity).paper().contentColumn()
            } else {
                YouTubePanel(video: video, player: player,
                             waitingForText: study.busy && study.rows.first?.result.isEmpty == true)
                    .id(video.id)
            }
        } else if let av = player.av {
            VideoPlayer(player: av)
        }
    }

    @ViewBuilder private var empty: some View {
        if study.busy {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "waveform").font(.largeTitle).foregroundStyle(Color.jadeText)
                Text(l("Keep Patter open", "请保持 Patter 在前台")).font(.footnote).foregroundStyle(.secondary)
                Spacer()
            }
        } else if player.loaded {
            ScrollView {
                VStack(spacing: 12) {
                    Text(l("Add subtitles", "添加字幕")).font(.headline)
                    if player.video != nil {
                        let configured = app.settings.youTube?.configured == true
                        Text(l("Use a public link with Gemini, add subtitles or transcribe your own media file.",
                               "可用 Gemini 转写公开视频，也可添加字幕或转写自己的原文件。"))
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        if study.problem == nil || study.failedAt != .youtube {
                            Button(configured ? l("Transcribe with Gemini", "用 Gemini 转写") :
                                    l("Set up Gemini", "配置 Gemini 转写"),
                                   systemImage: configured ? "waveform" : "gearshape") {
                                stopSource()
                                study.transcribeLink(app)
                            }
                            .jadeButtonStyle(prominent: configured)
                            .accessibilityIdentifier("video.gemini")
                        }
                    }
                    Button(l("Paste transcript", "粘贴转录稿"), systemImage: "doc.on.clipboard") { load(.paste) }
                        .jadeButtonStyle(prominent: player.video == nil || app.settings.youTube?.configured != true)
                    Menu(l("Import", "导入"), systemImage: "folder") { captionSources }.glassButtonStyle()
                }.contentColumn().padding(.vertical, 18)
            }
        } else { Spacer() }
    }

    @ViewBuilder private var captionSources: some View {
        Section(l("Subtitles", "字幕")) {
            Button(l("Paste transcript", "粘贴转录稿"), systemImage: "doc.on.clipboard") { load(.paste) }
            Button(l("Import SRT or WebVTT", "导入 SRT 或 WebVTT"), systemImage: "captions.bubble") { load(.subtitles) }
            if player.video != nil {
                Button(l("Transcribe my file", "转写我的原文件"), systemImage: "folder") { load(.media) }
                Button(l("Transcribe from Photos", "转写相册中的原视频"), systemImage: "photo") { load(.library) }
            }
        }
    }

    private var captions: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 6) {
                    let rows = study.rows
                    ForEach(rows.indices, id: \.self) { i in
                        let row = rows[i]
                        let active = i == study.index
                        Button { study.select(i, app: app) } label: {
                            HStack(alignment: .top, spacing: 13) {
                                Text(TranscriptFormat.time(row.start ?? 0))
                                    .font(.caption.monospacedDigit()).foregroundStyle(active ? Color.jadeText : .secondary)
                                    .padding(.top, 3)
                                VStack(alignment: .leading, spacing: 7) {
                                    Text(row.source).font(.body.weight(active ? .semibold : .regular))
                                    if !hideTranslation && !row.result.isEmpty {
                                        Text(row.result).font(.subheadline).foregroundStyle(.secondary)
                                    }
                                }.multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(14).background(active ? Color.jade.opacity(0.095) : .clear,
                                                   in: RoundedRectangle(cornerRadius: 16))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).id(i).accessibilityIdentifier("caption.\(i)")
                        .contextMenu {
                            Button(l("View details", "查看详情"), systemImage: "text.magnifyingglass") { stopSource(); detail = row }
                            editButton(row, title: l("Edit subtitle", "校对字幕"))
                            Button(l("Copy original", "复制原文"), systemImage: "doc.on.doc") { UIPasteboard.general.string = row.source }
                            if !row.result.isEmpty {
                                Button(l("Copy translation", "复制译文"), systemImage: "translate") { UIPasteboard.general.string = row.result }
                            }
                        }
                    }
                }.contentColumn()
            }
            .onChange(of: study.index) { _, value in withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(value, anchor: .center) } }
            .onAppear { proxy.scrollTo(study.index, anchor: .center) }
        }
    }

    private func editButton(_ row: Entry, title: String) -> some View {
        Button(title, systemImage: "pencil") {
            stopSource()
            correction = study.correction(for: row)
        }
        .disabled(study.busy || voice.state != .idle)
        .accessibilityIdentifier("caption.edit")
    }

    private var transport: some View {
        VStack(spacing: 7) {
            if player.loaded && player.issue == nil {
                HStack {
                    if !player.speeds.isEmpty {
                        Menu {
                            ForEach(player.speeds, id: \.self) { rate in
                                Button(rate.formatted() + "×") { player.setSpeed(rate) }
                            }
                        } label: { Text(player.rate.formatted() + "×").font(.subheadline.monospacedDigit()) }
                    }
                    Spacer()
                    Menu {
                        ForEach(PracticeMode.allCases, id: \.self) { choice in
                            Button(choice.label, systemImage: choice.icon) {
                                player.mode = choice
                                if let current = study.current { player.focus(current) }
                            }
                        }
                    } label: { Label(player.mode.label, systemImage: player.mode.icon).font(.subheadline) }
                    if !player.audioOnly {
                        Spacer()
                        playButton(study, stopVoice: { app.playback.stop() })
                    }
                }.padding(.horizontal, 12).tint(Color.jadeText).disabled(!player.ready || voice.state != .idle)
            }
            HStack(spacing: 0) {
                IconAction(l("Previous", "上一句"), "backward.end.fill") { study.select(study.index - 1, app: app) }
                    .disabled(study.index == 0)
                IconAction(l("Replay", "重播本句"), "arrow.counterclockwise", active: true) { study.replay(app) }
                    .accessibilityIdentifier("caption.replay")
                IconAction(l("Next", "下一句"), "forward.end.fill") { study.select(study.index + 1, app: app) }
                    .disabled(study.index + 1 >= study.rows.count)
                Spacer(minLength: 0)
                if let current = study.current {
                    SaveWordButton(entry: current).simultaneousGesture(TapGesture().onEnded { stopSource() })
                }
                Button {
                    stopSource()
                    voice.discard()
                    practice.toggle()
                    if practice && player.mode == .continuous {
                        player.mode = .pause
                        if let current = study.current { player.focus(current) }
                    }
                } label: {
                    Label(practice ? l("Lines", "字幕") : l("Practice", "跟读"),
                          systemImage: practice ? "list.bullet" : "mic.fill")
                        .font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.7).frame(minHeight: 28)
                }.jadeButtonStyle(prominent: !practice).accessibilityIdentifier("caption.practice")
            }
            .disabled(voice.state != .idle).padding(.horizontal, 7).padding(.vertical, 5)
            .glassSurface(in: Capsule())
        }.contentColumn()
    }

    private func stopSource() {
        player.pause()
        app.playback.stop()
    }
}

@MainActor private func playButton(_ study: StudySession, stopVoice: @escaping () -> Void) -> some View {
    let playing = study.player.playing
    return Button(playing ? l("Pause", "暂停") : l("Play", "播放"),
                  systemImage: playing ? "pause.fill" : "play.fill") {
        stopVoice()
        study.togglePlayback()
    }.labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 36).accessibilityIdentifier("video.play")
}

private struct AudioTimeline: View {
    let study: StudySession
    let stopVoice: () -> Void
    @State private var scrubbing: Double?

    var body: some View {
        let duration = max(0.01, study.player.duration)
        let elapsed = min(scrubbing ?? study.player.time, duration)
        HStack(spacing: 10) {
            playButton(study, stopVoice: stopVoice)
                .jadeButtonStyle()
            VStack(spacing: 0) {
                Slider(value: Binding(get: { elapsed }, set: { scrubbing = $0 }), in: 0...duration) { editing in
                    if !editing, let value = scrubbing {
                        study.scrub(to: value)
                        scrubbing = nil
                    }
                }.accessibilityLabel(l("Audio position", "音频进度"))
                HStack {
                    Text(TranscriptFormat.time(elapsed))
                    Spacer()
                    Text(TranscriptFormat.time(duration))
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .disabled(!study.player.ready)
        .padding(.horizontal, 14).padding(.vertical, 9).paper()
    }
}

private struct VideoLanguages: View {
    @Environment(\.dismiss) private var dismiss
    @State var pair: LanguagePair
    let save: (LanguagePair) -> Void
    var body: some View {
        NavigationStack {
            VStack {
                LanguageBar(pair: $pair).contentColumn()
                Text(l("Translate the existing transcript again.", "使用已有转录稿重新翻译。"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(WorkspaceBackground())
            .navigationTitle(l("Languages", "语言")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton() }
                ToolbarItem(placement: .confirmationAction) { Button(l("Translate", "翻译")) { save(pair); dismiss() } }
            }
        }.presentationDetents([.medium])
    }
}
