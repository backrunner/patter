import SwiftUI
import UniformTypeIdentifiers

@main
struct PatterApp: App {
    @State private var app = AppModel()
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(app)
                .tint(.jadeText)
                .onOpenURL(perform: open)
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                    app.releaseModels()
                }
                .onChange(of: phase) { _, phase in
                    if phase == .background { app.background() }
                    #if PATTER_ICLOUD
                    if phase == .active { app.cloud.sync(app.settings) }
                    #endif
                }
        }
    }

    private func open(_ url: URL) {
        if url.scheme == "patter-pair" {
            app.pendingPairing = url.absoluteString
            app.openSettings(.mac)
        } else if url.isFileURL && url.pathExtension.lowercased() == "ttconfig" {
            do {
                app.pendingConfiguration = try LocalData.text(at: url, limit: 262144)
                app.openSettings(.data)
            } catch { app.issue = error.localizedDescription }
        } else if url.isFileURL && (TranslationImage.accepts(url) || url.pathExtension.lowercased() == "pdf") {
            app.tab = .translation
            app.photos.open(url)
        } else if url.isFileURL {
            let type = UTType(filenameExtension: url.pathExtension)
            if type?.conforms(to: .movie) == true || type?.conforms(to: .audio) == true ||
                ["srt", "vtt"].contains(url.pathExtension.lowercased()) {
                app.tab = .video
                app.incomingMedia = url
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var app
    private var failure: String? { app.issue ?? app.playback.problem ?? app.history.error ?? app.vocabulary.error }
    var body: some View {
        @Bindable var app = app
        TabView(selection: $app.tab) {
            Tab(l("Translate", "翻译"), systemImage: "translate", value: .translation) {
                TranslateView()
            }
            Tab(l("Conversation", "对话"), systemImage: "waveform", value: .conversation) {
                ConversationView()
            }
            Tab(l("Video", "视频"), systemImage: "play.rectangle", value: .video) {
                VideoView()
            }
            Tab(l("Words", "单词本"), systemImage: "book.closed", value: .vocabulary) {
                VocabularyView()
            }
        }
        .systemTranslation(app.service.system)
        .onChange(of: app.tab) { old, _ in
            if old == .translation { app.work.cancel() }
            app.playback.stop()
        }
        .sheet(isPresented: $app.showSettings, onDismiss: { app.settingsPath = [] }) { SettingsView(initial: app.settings) }
        .alert(l("Patter", "Patter"), isPresented: Binding(get: { failure != nil }, set: { _ in
            app.issue = nil
            app.playback.problem = nil
            app.history.error = nil
            app.vocabulary.error = nil
        })) {
            Button(l("OK", "好"), role: .cancel) {}
        } message: { Text(failure ?? "") }
    }
}

struct SettingsButton: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        Button(l("Settings", "设置"), systemImage: "gearshape") { app.openSettings() }
            .accessibilityIdentifier("settings.open")
    }
}
