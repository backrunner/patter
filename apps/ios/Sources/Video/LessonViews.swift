import SwiftUI

struct SavePracticeView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let study: StudySession
    @State private var title: String
    @State private var saving = false
    @State private var issue: String?

    init(study: StudySession) {
        self.study = study
        let useFirstLine = study.player.video != nil && study.name == "YouTube" ||
            study.name == l("Subtitles", "字幕") || study.name == l("Video", "视频") || study.name.isEmpty
        let suggestion = useFirstLine ? study.rows.first?.source.components(separatedBy: .newlines).first : study.name
        _title = State(initialValue: String((suggestion ?? study.name).prefix(70)))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(l("Title", "标题"), text: $title).accessibilityIdentifier("lesson.title")
                    LabeledContent(l("Current line", "当前句"), value: "\(study.index + 1) / \(study.rows.count)")
                } footer: {
                    Text(study.player.video == nil
                         ? l("Only subtitles and your place are saved on this device. You can attach the media again later.",
                             "本机仅保存字幕和当前进度。稍后可重新关联音视频，无需再次转写。")
                         : l("Saves subtitles, your place and the YouTube link on this device. Opening the practice loads the YouTube player.",
                             "字幕、当前进度和 YouTube 链接保存在本机。打开练习时会载入 YouTube 播放器。"))
                }
                if let issue { Text(issue).foregroundStyle(.red).font(.footnote) }
            }
            .navigationTitle(l("Save practice", "保存练习"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton().disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(l("Save", "保存")) {
                        saving = true
                        Task {
                            defer { saving = false }
                            do {
                                let lesson = try SavedLesson(study, title: title)
                                try await app.lessons.save(lesson)
                                if study.lessonID == lesson.summary.id { study.name = lesson.summary.title }
                                dismiss()
                            } catch { issue = error.localizedDescription }
                        }
                    }.disabled(saving || title.trimmed.isEmpty || title.trimmed.count > 120)
                        .accessibilityIdentifier("lesson.commit")
                }
            }
            .interactiveDismissDisabled(saving)
        }
        .presentationDetents([.medium, .large])
    }
}

struct SavedPractices: View {
    @Environment(AppModel.self) private var app
    let visible: Bool
    let open: () -> Void
    @State private var items = [SavedLesson.Summary]()
    @State private var pending: SavedLesson.Summary?
    @State private var deleting: SavedLesson.Summary?
    @State private var loading = false
    @State private var expanded = false

    // The active practice already has a resume control. Otherwise offer the
    // most recent save immediately, including on compact phone screens.
    private var previewCount: Int { app.study.opened || app.study.busy ? 0 : 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !items.isEmpty {
                HStack {
                    Text(l("Saved practice", "已保存的练习")).font(.headline)
                    Spacer()
                    if items.count > previewCount {
                        Button {
                            expanded.toggle()
                        } label: {
                            HStack(spacing: 5) {
                                Text(expanded ? l("Collapse", "收起") : l("All (\(items.count))", "全部（\(items.count)）"))
                                Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                            }.frame(minHeight: 36)
                        }.font(.subheadline).accessibilityIdentifier("lesson.toggle")
                    }
                }.padding(.horizontal, 6)
            }
            ForEach(items.prefix(expanded ? items.count : previewCount)) { item in
                HStack(spacing: 6) {
                    Button {
                        if app.study.hasChanges { pending = item }
                        else { read(item) }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: item.youTubeID == nil ? "captions.bubble" : "play.rectangle")
                                .foregroundStyle(Color.jadeText).font(.title3).frame(width: 32)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(item.title).font(.body.weight(.medium)).lineLimit(2)
                                Text((item.youTubeID == nil ? "" : "YouTube · ") + item.pair.from.short + " → " +
                                     item.pair.to.short + " · \(item.index + 1) / \(item.count)")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }.multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("lesson.open")
                    Button(l("Delete practice", "删除练习"), systemImage: "trash") { deleting = item }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).tint(.secondary)
                        .frame(minWidth: 44, minHeight: 44).accessibilityIdentifier("lesson.delete")
                }
                .padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 12).paper()
            }
        }
        .padding(.bottom, items.isEmpty ? 0 : 18)
        .disabled(loading)
        .task(id: visible) {
            guard visible else { return }
            do {
                let latest = try await app.lessons.list()
                if !Task.isCancelled { items = latest; expanded = false }
            } catch { if !Task.isCancelled { app.issue = error.localizedDescription } }
        }
        .confirmationDialog(l("Replace the current practice?", "替换当前练习？"),
                            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { item in
            Button(l("Open saved practice", "打开已保存的练习"), role: .destructive) { read(item) }
        } message: { _ in Text(l("Unsaved changes will be lost.", "尚未保存的修改将丢失。")) }
        .confirmationDialog(l("Delete this saved practice?", "删除已保存的练习？"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { item in
            Button(l("Delete", "删除"), role: .destructive) {
                Task {
                    do {
                        try await app.lessons.remove(item.id)
                        items.removeAll { $0.id == item.id }
                    } catch { app.issue = error.localizedDescription }
                }
            }
        } message: { Text($0.title) }
    }

    private func read(_ item: SavedLesson.Summary) {
        loading = true
        Task {
            defer { loading = false }
            do {
                let lesson = try await app.lessons.read(item.id)
                guard app.tab == .video, visible, app.incomingMedia == nil else { return }
                app.playback.stop()
                try app.study.restore(lesson)
                open()
            } catch { app.issue = error.localizedDescription }
        }
    }
}
