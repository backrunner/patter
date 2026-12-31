import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVKit

enum VideoImport: Int, Identifiable {
    case youtube, library, media, subtitles, paste, playbackLibrary, playbackFile
    var id: Self { self }
}

struct VideoView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @State private var practice = false
    @State private var library = false
    @State private var files = false
    @State private var subtitleFile = false
    @State private var playbackOnly = false
    @State private var input: VideoImport?
    @State private var submission: (video: YouTubeVideo?, cues: [Cue])?
    @State private var pickerItem: PhotosPickerItem?
    @State private var attaching = false
    @State private var requested: VideoImport?
    @State private var confirmReplacement = false
    @State private var confirmOpenFile = false
    private var study: StudySession { app.study }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    LanguageBar(pair: Binding(get: { study.pair }, set: { pair in
                        if study.opened { study.change(pair, app: app) } else { study.pair = pair }
                    })).disabled(study.busy)
                    if study.opened || study.busy || study.problem != nil {
                        Button { practice = true } label: {
                            HStack(spacing: 15) {
                                Image(systemName: "play.circle.fill").font(.largeTitle)
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(study.name.isEmpty ? l("Current session", "当前练习") : study.name)
                                        .font(.headline).lineLimit(1)
                                    Text(study.status ?? l("Continue · \(study.rows.count) lines", "继续练习 · \(study.rows.count) 句"))
                                        .font(.subheadline)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").font(.subheadline)
                            }.padding(18).foregroundStyle(Color.jadeText).paper().contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("video.resume")
                    }
                    VStack(spacing: 0) {
                        SavedPractices(visible: !practice && !app.showSettings) { practice = true }
                        mediaSources
                    }
                    Text(l("Subtitles", "字幕")).font(.headline).padding(.leading, 6).padding(.top, 2)
                    VStack(spacing: 0) {
                        option(.subtitles, l("Import subtitles", "导入字幕"), "SRT · WebVTT", "captions.bubble")
                        Divider().padding(.leading, 70)
                        option(.paste, l("Paste transcript", "粘贴转录稿"), l("With timestamps", "带时间戳的文本"), "doc.on.clipboard")
                    }.paper().padding(.top, -6)
                }.contentColumn().padding(.vertical, 16)
            }
            .background(WorkspaceBackground())
            .navigationTitle(l("Video", "视频"))
            .toolbar { ToolbarItem(placement: .topBarTrailing) { SettingsButton() } }
            .navigationDestination(isPresented: $practice) {
                PracticeView(study: study, load: { request($0, attach: true) }) {
                    practice = false
                    study.close()
                }
            }
        }
        .photosPicker(isPresented: $library, selection: $pickerItem, matching: .videos)
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            pickerItem = nil
            study.importVideo(item, app: app, attach: attaching, playbackOnly: playbackOnly)
            practice = true
        }
        .fileImporter(isPresented: $files, allowedContentTypes: subtitleFile ? [.data] : [.movie, .audio]) { result in
            switch result {
            case .success(let url):
                if subtitleFile { study.importCaptions(url, app: app, replace: !attaching) }
                else if playbackOnly { study.attachPlayback(MediaFile(url)) }
                else { study.importMedia(MediaFile(url), app: app, attach: attaching) }
                practice = true
            case .failure(let error): if (error as NSError).code != NSUserCancelledError { app.issue = error.localizedDescription }
            }
        }
        .sheet(item: $input, onDismiss: applySubmission) { kind in
            TranscriptInput(youtube: kind == .youtube) { video, cues in
                submission = (video, cues)
            }
        }
        .confirmationDialog(l("Replace the current transcript?", "替换当前转录稿？"), isPresented: $confirmReplacement,
                            titleVisibility: .visible) {
            Button(l("Replace", "替换"), role: .destructive) { if let requested { show(requested) } }
        } message: { Text(l("Save your practice or export any subtitles you want to keep.", "请先保存练习或导出需要保留的字幕。")) }
        .confirmationDialog(l("Open this file and replace the current session?", "打开文件并替换当前练习？"),
                            isPresented: $confirmOpenFile, titleVisibility: .visible) {
            Button(l("Open", "打开"), role: .destructive) { openIncoming() }
            Button(l("Cancel", "取消"), role: .cancel) { app.incomingMedia = nil }
        }
        .onChange(of: app.incomingMedia, initial: true) { _, url in
            if url != nil {
                if study.hasChanges { confirmOpenFile = true }
                else { openIncoming() }
            }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { study.player.pause(); study.cancel() }
        }
        .onChange(of: app.tab) { _, tab in if tab != .video { study.player.pause() } }
        .onChange(of: app.settings) { _, _ in study.cancel() }
    }

    // Start only after the input sheet is gone. Otherwise the sheet can
    // dismiss a newly presented sharing prompt together with itself.
    private func applySubmission() {
        guard let submission else { return }
        self.submission = nil
        if let video = submission.video { study.youtube(video, captions: submission.cues, app: app) }
        else { study.paste(submission.cues, app: app, replace: !attaching) }
        practice = true
    }

    private func openIncoming() {
        guard let url = app.incomingMedia else { return }
        app.incomingMedia = nil
        if ["srt","vtt"].contains(url.pathExtension.lowercased()) {
            study.importCaptions(url, app: app, replace: true)
        } else { study.importMedia(MediaFile(url), app: app, attach: false) }
        practice = true
    }

    private var mediaSources: some View {
        VStack(spacing: 0) {
            option(.youtube, "YouTube", l("Transcribe a public link or add subtitles", "转写公开视频，或导入字幕跟读"), "play.rectangle")
            Divider().padding(.leading, 70)
            option(.library, l("Photo library", "相册视频"), l("Transcribe and translate", "从视频转写双语字幕"), "photo.on.rectangle")
            Divider().padding(.leading, 70)
            option(.media, l("Audio or video", "音频或视频文件"), l("Choose from Files", "从「文件」导入"), "folder")
        }.paper()
    }

    private func option(_ source: VideoImport, _ title: String, _ description: String, _ icon: String) -> some View {
        Button { request(source, attach: false) } label: {
            HStack(spacing: 15) {
                Image(systemName: icon).font(.system(size: 20, weight: .medium)).foregroundStyle(Color.jadeText)
                    .frame(width: 40, height: 40).background(Color.jade.opacity(0.09), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.body.weight(.medium))
                    Text(description).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 17).padding(.vertical, 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityIdentifier("video.import.\(source)")
    }

    private func request(_ type: VideoImport, attach: Bool) {
        study.player.pause()
        app.playback.stop()
        attaching = attach
        if study.hasChanges && type != .playbackLibrary && type != .playbackFile {
            requested = type
            confirmReplacement = true
        } else { show(type) }
    }

    private func show(_ type: VideoImport) {
        playbackOnly = type == .playbackLibrary || type == .playbackFile
        switch type {
        case .youtube, .paste: input = type
        case .library, .playbackLibrary: library = true
        case .subtitles, .media, .playbackFile: subtitleFile = type == .subtitles; files = true
        }
    }
}

struct TranscriptInput: View {
    @Environment(\.dismiss) private var dismiss
    let youtube: Bool
    let accept: (YouTubeVideo?, [Cue]) -> Void
    @State private var link = ""
    @State private var transcript = ""
    @State private var problem: String?
    @State private var loading = false
    @State private var importing = false
    @State private var job: Task<Void, Never>?
    @FocusState private var focus: Field?
    private enum Field { case link, text }

    var body: some View {
        NavigationStack {
            Form {
                if youtube {
                    Section {
                        TextField("https://youtu.be/…", text: $link)
                            .focused($focus, equals: .link)
                            .textInputAutocapitalization(.never).keyboardType(.URL).autocorrectionDisabled()
                            .accessibilityIdentifier("video.url")
                    } header: { Text(l("Video link", "视频链接")) } footer: {
                        Text(l("Open a public video to transcribe with Gemini, or paste timed text below. Playback uses YouTube.",
                               "打开后可选用 Gemini 转写公开视频，也可在下方粘贴带时间戳的转录稿。播放使用 YouTube。"))
                    }
                }
                Section {
                    ZStack(alignment: .topLeading) {
                        if transcript.isEmpty {
                            Text(verbatim: "0:00  Good morning.\n0:03  How are you?").foregroundStyle(.tertiary)
                                .padding(.vertical, 8).padding(.horizontal, 5)
                        }
                        TextEditor(text: $transcript).frame(minHeight: 125, maxHeight: 280)
                            .scrollContentBackground(.hidden).focused($focus, equals: .text)
                            .autocorrectionDisabled().textInputAutocapitalization(.never).accessibilityIdentifier("video.transcript")
                    }
                    Button(l("Import SRT or WebVTT", "导入 SRT 或 WebVTT"), systemImage: "folder") {
                        focus = nil
                        importing = true
                    }
                } header: { Text(youtube ? l("Transcript (optional)", "转录稿（可稍后添加）") : l("Transcript", "转录稿")) }
                if let problem { Text(problem).font(.subheadline).foregroundStyle(.red) }
            }
            .navigationTitle(youtube ? "YouTube" : l("Paste transcript", "粘贴转录稿"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton() }
                ToolbarItem(placement: .confirmationAction) {
                    if loading { ProgressView() }
                    else {
                        Button(l("Open", "打开")) { parse() }
                            .disabled(youtube ? link.trimmed.isEmpty : transcript.trimmed.isEmpty)
                            .accessibilityIdentifier("video.open")
                    }
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
                do { transcript = try LocalData.text(at: result.get()) }
                catch { if (error as NSError).code != NSUserCancelledError { problem = error.localizedDescription } }
            }
            .onDisappear { job?.cancel() }
        }
    }

    private func parse() {
        focus = nil
        loading = true
        job = Task {
            defer { loading = false }
            do {
                let video = try youtube ? YouTubeVideo(link) : nil
                let raw = transcript
                let cues = try await Task.detached { raw.trimmed.isEmpty ? [] : try CaptionFile.parse(raw) }.value
                try Task.checkCancellation()
                accept(video, cues)
                dismiss()
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}
