import SwiftUI
import AVFAudio
import PatterWorker

enum SectionTab: Hashable { case translation, conversation, video, vocabulary }
enum SettingsPage: String, Hashable, Identifiable {
    case general, text, speech, photo, youtube, models, mac, data, privacy
    var id: Self { self }
    var title: String {
        switch self {
        case .general: l("Shared model", "共用模型")
        case .text: l("Translation", "翻译")
        case .speech: l("Speech", "语音识别")
        case .photo: l("Photos & OCR", "图片与文字识别")
        case .youtube: l("YouTube transcription", "YouTube 转写")
        case .models: l("Offline models", "离线模型")
        case .mac: l("Pair a Mac", "配对 Mac")
        case .data: l("Transfer & sync", "迁移与同步")
        case .privacy: l("Privacy", "隐私")
        }
    }
}

@Observable @MainActor final class AppModel {
    var tab = SectionTab.translation
    var pair: LanguagePair {
        didSet {
            if oldValue != pair {
                UserDefaults.standard.set(try? JSONEncoder().encode(pair), forKey: "languagePair")
            }
        }
    }
    private(set) var settings = Preferences()
    var showSettings = false
    var settingsPath: [SettingsPage] = []
    var pendingPairing = ""
    var pendingConfiguration = ""
    var issue: String?
    #if PATTER_ICLOUD
    let cloud = CloudSettings()
    #endif
    let service: TranslationService
    let history = HistoryStore()
    let vocabulary = VocabularyStore()
    let playback = Playback()
    let work = TextWorkspace()
    let study = StudySession()
    let lessons = LessonArchive()
    var incomingMedia: URL?
    let photos = PhotoPicker()

    init() {
        let saved = UserDefaults.standard.data(forKey: "languagePair")
        pair = saved.flatMap { try? JSONDecoder().decode(LanguagePair.self, from: $0) } ?? .init()
        service = TranslationService(models: ModelLibrary())
        do { settings = try SettingsVault.load() }
        catch { issue = error.localizedDescription }
    }

    func openSettings(_ page: SettingsPage? = nil) {
        playback.stop()
        settingsPath = page.map { [$0] } ?? []
        showSettings = true
    }

    func save(_ next: Preferences, sync: Bool = true) throws {
        guard next != settings else { return }
        try SettingsVault.save(next)
        revokeSharing()
        settings = next
        #if PATTER_ICLOUD
        if sync { cloud.sync(next, changed: true) }
        #endif
    }

    func reset() throws {
        try SettingsVault.remove()
        #if PATTER_ICLOUD
        cloud.setEnabled(false, settings)
        #endif
        work.clear()
        revokeSharing()
        settings = Preferences()
        pair = LanguagePair()
    }

    func display(_ entry: Entry) {
        photos.current = nil
        pair = entry.pair
        work.display(entry)
        tab = .translation
    }

    func background() {
        playback.stop()
        revokeSharing()
        releaseModels()
    }

    func releaseModels() {
        Task.detached(priority: .utility) { PatterModelsBridge.unloadAllModels() }
        Task { await EmbeddedInference.shared.unload() }
    }

    func revokeSharing() {
        study.player.pause()
        study.cancel()
        work.cancel()
        service.reset()
    }
}

@Observable @MainActor final class Playback: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private(set) var speaking: String?
    private var utterance: AVSpeechUtterance?
    private var route: UUID?
    private var preparing: Task<Void, Never>?
    var problem: String?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func toggle(_ text: String, language: Language) {
        guard !text.trimmed.isEmpty else { return }
        let same = speaking == text
        stop()
        guard !same else { return }
        guard let voice = AVSpeechSynthesisVoice(language: language.speechID) ?? AVSpeechSynthesisVoice(language: language.code) else {
            problem = l("No voice is installed for this language.", "设备上没有此语言的朗读声音。")
            return
        }
        let item = AVSpeechUtterance(string: text)
        item.voice = voice
        item.rate = AVSpeechUtteranceDefaultSpeechRate * 0.92
        utterance = item
        speaking = text
        let id = UUID()
        route = id
        preparing = Task {
            do {
                try await AudioRoute.shared.begin(.speech, for: id)
                try Task.checkCancellation()
                guard route == id else { AudioRoute.release(id); return }
                synthesizer.speak(item)
            } catch {
                if route == id { stop(); problem = error.localizedDescription }
            }
        }
    }

    func stop() {
        guard utterance != nil else { return }
        utterance = nil
        speaking = nil
        synthesizer.stopSpeaking(at: .immediate)
        preparing?.cancel()
        preparing = nil
        AudioRoute.release(route)
        route = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in
            if self.utterance.map(ObjectIdentifier.init) == id { self.stop() }
        }
    }
}

struct ListenButton: View {
    @Environment(AppModel.self) private var app
    let value: String
    let language: Language
    var body: some View {
        let playing = app.playback.speaking == value
        IconAction(playing ? l("Stop reading", "停止朗读") : l("Listen", "朗读"),
                   playing ? "stop.fill" : "speaker.wave.2", active: playing) {
            app.playback.toggle(value, language: language)
        }
    }
}
