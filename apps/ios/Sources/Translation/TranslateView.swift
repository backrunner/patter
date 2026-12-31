import SwiftUI
import PhotosUI

struct TranslateView: View {
    @Environment(AppModel.self) private var app
    @FocusState private var focused: Bool
    @State private var dictating = false
    @State private var history = false

    private var work: TextWorkspace { app.work }

    var body: some View {
        @Bindable var picker = app.photos
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    LanguageBar(pair: Binding(get: { app.pair }, set: { work.changePair($0, app: app) }))
                    input
                    if let failure = work.failure {
                        InlineFailure(message: failure, retry: { work.schedule(app) },
                                      settings: { app.openSettings(.text) })
                    }
                    if work.busy || !work.result.isEmpty {
                        ResultCard(text: work.result, language: app.pair.to,
                                   origin: work.origin ?? "", busy: work.busy, entry: work.displayed)
                    } else if !focused && work.input.isEmpty && !app.history.entries.isEmpty {
                        RecentTranslations { history = true }
                    }
                }
                .contentColumn().padding(.top, 14).padding(.bottom, 26)
            }
            .background(WorkspaceBackground())
            .scrollDismissesKeyboard(.interactively)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { BrandTitle() }.sharedBackgroundHidden()
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if focused {
                        Button(l("Done", "完成"), systemImage: "keyboard.chevron.compact.down") { focused = false }
                            .accessibilityIdentifier("text.dismiss")
                    } else {
                        Button(l("History", "历史记录"), systemImage: "clock") { history = true }
                            .accessibilityIdentifier("history.open")
                        SettingsButton()
                    }
                }
            }
            .navigationDestination(item: $picker.current) { item in
                PhotoView(input: item, pair: app.pair.reversed).id(item.id)
            }
            .sheet(isPresented: $history) { HistoryView() }
            .sheet(isPresented: $dictating) { VoiceInputView() }
            .onChange(of: picker.current) { _, current in
                focused = false
                if current != nil { work.cancel(); app.playback.stop() }
            }
        }
        .modifier(PhotoSources(picker: picker))
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 4) {
                TextField(l("Enter text", "输入要翻译的文字"),
                          text: Binding(get: { work.input }, set: { work.edit($0, app: app) }), axis: .vertical)
                    .font(.title2).lineLimit(focused ? 2...6 : 5...12).focused($focused)
                    .textFieldStyle(.plain)
                    .padding(.top, 5).padding(.leading, 6)
                    .accessibilityIdentifier("text.input")
                if !work.input.isEmpty {
                    IconAction(l("Clear", "清空"), "xmark.circle.fill") { work.clear(); app.playback.stop() }
                        .accessibilityIdentifier("text.clear").padding(.top, -4).padding(.trailing, -7)
                }
            }
            if work.input.isEmpty {
                PasteButton(payloadType: String.self) { values in
                    work.edit(values.joined(separator: "\n"), app: app)
                }
                .labelStyle(.titleAndIcon).controlSize(.small).buttonBorderShape(.capsule)
                .padding(.leading, 4).padding(.bottom, 6)
            }
            if app.photos.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(l("Opening image…", "正在打开图片…")).font(.subheadline)
                    Spacer()
                    Button(l("Cancel", "取消")) { app.photos.cancel() }
                }.padding(.horizontal, 6)
            }
            HStack(spacing: 3) {
                IconAction(l("Voice input", "语音输入"), "mic", active: true) {
                    focused = false
                    work.cancel()
                    app.playback.stop()
                    dictating = true
                }.accessibilityIdentifier("input.mic")
                IconAction(l("Take a photo", "拍照翻译"), "camera", active: true) {
                    focused = false
                    app.photos.shoot()
                }.accessibilityIdentifier("input.camera")
                IconAction(l("Choose photo", "相册翻译"), "photo.on.rectangle", active: true) {
                    focused = false
                    app.photos.album = true
                }.accessibilityIdentifier("input.album")
                Menu {
                    Button(l("Open image or PDF", "打开图片或 PDF"), systemImage: "folder") {
                        focused = false
                        app.photos.files = true
                    }
                    Button(l("Paste image", "粘贴图片"), systemImage: "doc.on.clipboard") {
                        if let image = UIPasteboard.general.image { app.photos.open(image) }
                        else { app.photos.problem = l("Copy an image first.", "请先复制一张图片。") }
                    }
                    if !work.input.isEmpty {
                        Button(l("Read original", "朗读原文"), systemImage: "speaker.wave.2") {
                            app.playback.toggle(work.input, language: app.pair.from)
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.body.bold()).frame(width: 42, height: 44)
                }.accessibilityLabel(l("More", "更多")).tint(Color.jadeText)
                Spacer(minLength: 0)
                if work.busy {
                    Button { work.cancel() } label: {
                        Image(systemName: "stop.fill").frame(width: 24, height: 30)
                    }
                    .buttonBorderShape(.circle).jadeButtonStyle()
                    .accessibilityLabel(l("Stop", "停止"))
                } else {
                    Button {
                        focused = false
                        work.schedule(app)
                    } label: {
                        Image(systemName: "arrow.up").font(.system(size: 20, weight: .semibold))
                            .frame(width: 24, height: 30)
                    }
                    .buttonBorderShape(.circle).jadeButtonStyle()
                    .disabled(work.input.trimmed.isEmpty)
                    .accessibilityLabel(l("Translate", "翻译")).accessibilityIdentifier("text.submit")
                }
            }
        }
        .padding(14).paper()
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.jade.opacity(0.42), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
    }
}

extension ToolbarContent {
    @ToolbarContentBuilder func sharedBackgroundHidden() -> some ToolbarContent {
        if #available(iOS 26, *) { sharedBackgroundVisibility(.hidden) }
        else { self }
    }
}
