import SwiftUI

struct PhotoView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @State private var work: PhotoWorkspace
    @State private var selected: PhotoLine?
    @State private var started = false
    @State private var expanded = false

    init(input: PhotoInput, pair: LanguagePair) {
        _work = State(initialValue: PhotoWorkspace(input: input, pair: pair))
    }

    var body: some View {
        VStack(spacing: 12) {
            if !expanded { header }
            if work.mode == .overlay {
                PhotoCanvas(image: work.input.image, lines: work.lines, hideLabels: work.showOriginal) { selected = $0 }
                    .id(work.input.id)
                    .clipShape(RoundedRectangle(cornerRadius: expanded ? 0 : 15)).padding(.horizontal, expanded ? 0 : 10)
                    .overlay(alignment: .bottomTrailing) {
                        pictureControls
                    }
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        Image(decorative: work.input.image, scale: 1).resizable().scaledToFit().background(.white).frame(maxHeight: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        if work.mode == .lines {
                            let rows = work.readingLines
                            LazyVStack(spacing: 0) {
                                ForEach(rows) { line in
                                    BilingualView(entry: Entry(id: line.id, source: line.source, result: line.result, pair: work.pair)) {
                                        selected = line
                                    }.contextMenu {
                                        Button(l("Copy original", "复制原文"), systemImage: "doc.on.doc") { UIPasteboard.general.string = line.source }
                                        if !line.result.isEmpty {
                                            Button(l("Copy translation", "复制译文"), systemImage: "translate") { UIPasteboard.general.string = line.result }
                                        }
                                        Button(l("Edit in Translate", "在翻译中编辑"), systemImage: "pencil") { edit(line) }
                                    }
                                    if line.id != rows.last?.id { Divider().padding(.leading, 17) }
                                }
                            }.paper(20)
                        } else if !work.fullText.isEmpty {
                            ResultCard(text: work.fullText, language: work.pair.to, origin: app.settings.vlmConnection.host,
                                       busy: work.busy, entry: nil)
                        }
                    }.contentColumn().padding(.bottom, 8)
                }
            }
            if let note = work.note, work.mode != .visual && !expanded {
                Text(note).font(.footnote).foregroundStyle(.secondary).contentColumn()
            }
            if let failure = work.failure, !expanded {
                InlineFailure(message: failure, retry: { work.start(app) }, settings: {
                    app.openSettings(work.mode == .visual || work.lines.isEmpty ? .photo : .text)
                }).contentColumn()
            }
            if !expanded { controls }
        }
        .background(WorkspaceBackground())
        .toolbar(.hidden, for: .tabBar)
        .toolbar(expanded ? .hidden : .visible, for: .navigationBar)
        .navigationTitle(l("Photo translation", "图片翻译"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(l("Take a photo", "拍照"), systemImage: "camera") { app.photos.shoot() }
                    Button(l("Choose photo", "选择照片"), systemImage: "photo") { app.photos.album = true }
                    Button(l("Open file", "打开文件"), systemImage: "folder") { app.photos.files = true }
                    Divider()
                    if !work.source.isEmpty {
                        Button(l("Copy original", "复制全部原文"), systemImage: "doc.on.doc") { UIPasteboard.general.string = work.source }
                    }
                    Button(l("Photos & OCR", "图片与文字识别"), systemImage: "gearshape") { app.openSettings(.photo) }
                } label: { Image(systemName: "ellipsis") }.accessibilityLabel(l("More", "更多"))
            }
        }
        .sheet(item: $selected) { line in
            EntryDetail(entry: entry(line), correction: work.correction(for: line)) { edit(line) }
        }
        .task {
            if !started { started = true; work.start(app) }
        }
        .onChange(of: app.settings) { _, _ in work.configure(app) }
        .onChange(of: work.mode) { _, _ in expanded = false }
        .onChange(of: app.showSettings) { _, open in if open { work.cancel() } }
        .onChange(of: phase) { _, value in if value == .background { work.cancel() } }
        .onDisappear { work.cancel(); app.playback.stop() }
    }

    private var header: some View {
        VStack(spacing: 12) {
            LanguageBar(pair: Binding(get: { work.pair }, set: { work.change($0, app: app) }))
            Picker(l("Layout", "显示方式"), selection: Binding(get: { work.mode }, set: { work.select($0, app: app) })) {
                ForEach(PhotoMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("photo.mode")
        }.contentColumn().padding(.top, 6)
    }

    private var pictureControls: some View {
        HStack(spacing: 8) {
            Button {
                expanded.toggle()
            } label: {
                Image(systemName: expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(width: 24, height: 30)
            }
            .buttonBorderShape(.circle).glassButtonStyle()
            .accessibilityLabel(expanded ? l("Exit full screen", "退出全屏") : l("Full screen", "全屏"))
            .accessibilityIdentifier("photo.expand")
            Spacer()
            if work.hasOverlay {
                Button { work.showOriginal.toggle() } label: {
                    Label(work.showOriginal ? l("Translation", "译文") : l("Original", "原图"),
                          systemImage: work.showOriginal ? "translate" : "eye")
                        .font(.subheadline.weight(.medium)).padding(.vertical, 4)
                }.glassButtonStyle()
            }
        }.padding(.horizontal, 20).padding(.bottom, 8)
    }

    private var controls: some View {
        HStack(spacing: 7) {
            if let document = work.input.document {
                let index = work.input.page
                IconAction(l("Previous page", "上一页"), "chevron.left") { work.start(app, page: index - 1) }
                    .disabled(index == 0)
                Text("\(index + 1) / \(document.count)").font(.footnote.monospacedDigit()).lineLimit(1)
                IconAction(l("Next page", "下一页"), "chevron.right") { work.start(app, page: index + 1) }
                    .disabled(index >= document.count - 1)
            }
            if let status = work.status {
                ProgressView().controlSize(.small)
                Text(status).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
                IconAction(l("Stop", "停止"), "stop.circle", active: true) { work.cancel() }
            } else if work.interrupted {
                Spacer()
                Button(l("Continue", "继续"), systemImage: "play.fill") { work.start(app) }.glassButtonStyle()
            } else if work.mode == .overlay && !work.hasOverlay && !work.lines.isEmpty {
                Text(l("No text positions. Open Lines.", "没有文字位置，请切换到逐行查看。")).font(.footnote).foregroundStyle(.secondary)
            } else {
                if work.input.document == nil {
                    IconAction(l("New photo", "重新拍照"), "camera", active: true) { app.photos.shoot() }
                    IconAction(l("Choose photo", "选择照片"), "photo", active: true) { app.photos.album = true }
                }
                Spacer(minLength: 0)
                if work.hasResults {
                    ListenButton(value: work.translated, language: work.pair.to)
                    CopyButton(value: work.translated)
                    PhotoShareButton(work: work)
                }
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 5).glassSurface(in: Capsule())
        .contentColumn().padding(.bottom, 8)
    }

    private func entry(_ line: PhotoLine) -> Entry {
        let items = work.mode == .lines ? work.readingLines : work.lines
        let value = items.first(where: { $0.id == line.id }) ?? line
        return Entry(source: value.source, result: value.result, pair: work.pair)
    }

    private func edit(_ line: PhotoLine) {
        let value = entry(line)
        app.display(value)
        if value.result.isEmpty { app.work.schedule(app) }
    }
}
