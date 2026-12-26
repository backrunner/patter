import AppKit
import CaptureKit
import Combine
import PatterLanguageKit
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Page: String, CaseIterable, Identifiable {
        case translate, sources, screen, documents, transcript
        case general, shortcuts, languages, captions, models, connections, usage, privacy
        var id: Self { self }
        static let workspace: [Page] = [.translate, .screen, .documents, .sources, .transcript]
        static let preferences: [Page] = [.general, .shortcuts, .languages, .captions]
        static let engine: [Page] = [.models, .connections, .usage, .privacy]
        static let settings = preferences + engine
        var isSettings: Bool { Self.settings.contains(self) }
        var title: String {
            switch self {
            case .translate: return l("Translate", "翻译")
            case .sources: return l("Live captions", "实时字幕")
            case .transcript: return l("Transcript", "转写记录")
            case .screen: return l("Screen translation", "屏幕翻译")
            case .documents: return l("Documents", "文档翻译")
            case .general: return l("General", "通用")
            case .shortcuts: return l("Shortcuts", "快捷键")
            case .captions: return l("Caption style", "字幕外观")
            case .languages: return l("Languages", "语言")
            case .models: return l("Models", "模型")
            case .connections: return l("Connections", "连接")
            case .usage: return l("Usage", "用量")
            case .privacy: return l("Privacy", "隐私")
            }
        }
        var icon: String {
            switch self {
            case .translate: return "translate"
            case .sources: return "waveform"
            case .transcript: return "text.alignleft"
            case .screen: return "viewfinder"
            case .documents: return "doc.text"
            case .general: return "gearshape"
            case .shortcuts: return "command"
            case .captions: return "captions.bubble"
            case .languages: return "globe"
            case .models: return "square.stack.3d.up"
            case .connections: return "link"
            case .usage: return "chart.bar.xaxis"
            case .privacy: return "hand.raised"
            }
        }
        /// The settings pane shown by ⌘, and the quick panel's Settings entry: the last one the user visited.
        static var lastSettings: Page {
            guard let page = Page(rawValue: UserDefaults.standard.string(forKey: "settingsPane") ?? ""), page.isSettings else { return .general }
            return page
        }
    }
    let library: ModelLibrary
    let pipeline: LivePipeline
    let inferenceHost = InferenceHostController()
    let updater: AppUpdater
    @Published var remoteConfiguration = (try? RemoteConfiguration.load()) ?? RemoteConfiguration()
    let screenTranslation = ScreenTranslation()
    let documentTranslation = DocumentTranslation()
    let quickTranslator = QuickTranslator()
    private var voiceSettingsObserver: AnyCancellable?
    let archive: TranscriptArchive
    private let saveTranscripts: () -> Bool
    private var archiveSession = UUID()
    private var deletedArchiveSession: String?
    private var archiveDate = Date()
    @Published var page: Page? = .translate {
        didSet { if let page, page.isSettings { UserDefaults.standard.set(page.rawValue, forKey: "settingsPane") } }
    }
    @Published var sources: [AudioProcessSource] = []
    @Published var selected: [UInt32: AudioProcessSource] = [:]
    @Published var inputDevices: [AudioInputDevice] = []
    @Published var selectedInputs: [UInt32: AudioInputDevice] = [:]
    @Published var active: [UInt64: String] = [:] { didSet { shareActivity() } }
    private var activeEpochs: [UInt64: UInt64] = [:]
    @Published var starting = Set<UInt64>() { didSet { shareActivity() } }
    @Published var blocked = Set(UserDefaults.standard.stringArray(forKey: "excludedSources") ?? [])
    @Published var captions: [Caption] = []
    private var committed = Set<Caption.ID>()
    private var trimmedSegments = [UInt64: UInt64]()
    private(set) var transcriptOrigin: UInt64?
    @Published private(set) var trimmedLines = 0
    let transcriptLimit: Int
    @Published var latest: [UInt64: Caption] = [:]
    @Published var focused: UInt64?
    @Published var includeSystem = UserDefaults.standard.bool(forKey: "preferSystemAudio") {
        didSet { UserDefaults.standard.set(includeSystem, forKey: "preferSystemAudio") }
    }
    @Published private(set) var monitoringSystem = false { didSet { shareActivity() } }
    private var systemTimer: Timer?
    private var readingCatalog = false
    private let enumerateSources: @Sendable () throws -> [AudioProcessSource]
    private let enumerateInputs: @Sendable () throws -> [AudioInputDevice]
    private var excludedWhileActive = Set<UInt64>()
    private var enrolledOwners = [UInt32: String]()
    private var audioObjectForTrack = [UInt64: UInt32]()
    private var inputDeviceForTrack = [UInt64: UInt32]()
    @Published private var stereoInstances = Set<String>()
    @Published private var stereoInputUIDs = Set<String>()
    private var systemAttempts = Set<String>()
    private var omitted = Set<String>()
    private var enrolled: [UInt32: AudioProcessSource] = [:]
    private var enrolledInputs: [UInt32: AudioInputDevice] = [:]
    private var preferredBundles = Set(UserDefaults.standard.stringArray(forKey: "preferredAudioApps") ?? [])
    private var preferredInputUIDs = Set(UserDefaults.standard.stringArray(forKey: "preferredAudioInputs") ?? [])
    private var fileSequence = UInt64(UInt32.max)
    private let chromeLeaseDirectory: URL
    private var chromeLease: BrowserCaptureLease?
    private var chromeSources = Set<UInt32>()
    /// Captions start and stop by themselves with videos, calls and the apps in `automaticRules`.
    @Published private(set) var automaticCaptions = UserDefaults.standard.bool(forKey: "automaticCaptions")
    @Published private(set) var automaticRules = (UserDefaults.standard.dictionary(forKey: "automaticCaptionRules") as? [String: String] ?? [:])
        .compactMapValues(AutomaticPlayback.Rule.init)
    @Published var skipAutomaticMusic = UserDefaults.standard.object(forKey: "skipAutomaticMusic") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(skipAutomaticMusic, forKey: "skipAutomaticMusic")
            syncAutomaticMusicFilters()
        }
    }
    /// Automatic tracks currently suppressed because SoundAnalysis classifies them as music.
    @Published private(set) var musicSuppressedTracks = Set<UInt64>()
    /// Something the user stopped is still playing.
    @Published private(set) var holdingPlayback = false
    private var playback = AutomaticPlayback()
    private var automaticSources = Set<UInt32>()
    private var playbackObserver: AnyObject?
    private var playbackTimer: Timer?
    private var playbackCheckTask: Task<Void, Never>?
    private var playbackCheckGeneration: UInt64 = 0
    private var playbackChanged = false
    private var displayAwake = Set<String>()
    private let readDisplayWake: @Sendable () -> Set<String>
    private let observePlayback: (@escaping @Sendable () -> Void) -> AnyObject
    private let clock: () -> TimeInterval
    @Published var issue: String?
    @Published private(set) var captionPowerMode = CaptionPowerMode.normal
    @Published var nativeLanguage = UserDefaults.standard.string(forKey: "nativeLanguage") ?? "" {
        didSet { UserDefaults.standard.set(nativeLanguage, forKey: "nativeLanguage") }
    }
    var effectiveNativeLanguage: String {
        let trimmed = nativeLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? PatterLanguages.localTarget : trimmed
    }
    @Published var allowNativeLanguageCaptions = PatterLanguages.allowNativeLanguageCaptions {
        didSet { UserDefaults.standard.set(allowNativeLanguageCaptions, forKey: "allowNativeLanguageCaptions") }
    }
    @Published var target = UserDefaults.standard.string(forKey: "target") ?? PatterLanguages.effectiveNativeLanguage {
        didSet { UserDefaults.standard.set(target, forKey: "target") }
    }
    @Published var alternateTarget = UserDefaults.standard.string(forKey: "alternateTarget") ?? "" {
        didSet { UserDefaults.standard.set(alternateTarget, forKey: "alternateTarget") }
    }
    var effectiveAlternateTarget: String? {
        guard !target.isEmpty else { return nil }
        let trimmed = alternateTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              LanguageDetection.languageName(trimmed) != LanguageDetection.languageName(target) else { return nil }
        return trimmed
    }
    var onActivity: ((Bool) -> Void)?
    var onCaption: (() -> Void)?

    init(archive: TranscriptArchive = TranscriptArchive(), transcriptLimit: Int = 10_000,
         library: ModelLibrary? = nil,
         pipeline: LivePipeline = LivePipeline(),
         updater: AppUpdater? = nil,
         enableUpdater: Bool = false,
         initialPage: Page = .translate,
         chromeLeaseDirectory: URL = BrowserIntegration.support,
         enumerateSources: @escaping @Sendable () throws -> [AudioProcessSource] = { try AudioSourceCatalog.processes() },
         enumerateInputs: @escaping @Sendable () throws -> [AudioInputDevice] = { try AudioInputCatalog.devices() },
         readDisplayWake: @escaping @Sendable () -> Set<String> = { DisplayWake.applications() },
         observePlayback: @escaping (@escaping @Sendable () -> Void) -> AnyObject = { PlaybackObserver($0) },
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         saveTranscripts: @escaping () -> Bool = { UserDefaults.standard.bool(forKey: "saveTranscripts") }) {
        self.page = initialPage
        self.archive = archive
        self.library = library ?? ModelLibrary()
        self.pipeline = pipeline
        self.updater = updater ?? AppUpdater(enabled: enableUpdater)
        self.chromeLeaseDirectory = chromeLeaseDirectory
        self.enumerateSources = enumerateSources
        self.enumerateInputs = enumerateInputs
        self.readDisplayWake = readDisplayWake
        self.observePlayback = observePlayback
        self.clock = clock
        self.transcriptLimit = max(1, transcriptLimit)
        self.saveTranscripts = saveTranscripts
        voiceSettingsObserver = self.library.$ready.combineLatest($remoteConfiguration)
            .map { VoiceInput.Settings(localReady: $0.contains("asr"), configuration: $1) }
            .removeDuplicates()
            .sink { [weak quickTranslator] in quickTranslator?.voiceSettings = $0 }
        pipeline.onEvent = { [weak self] event in self?.receive(event) }
        self.library.onUse = { [weak self] kind in
            guard let self, self.remoteConfiguration.device(for: kind) != nil else { return }
            var next = self.remoteConfiguration
            next.use(nil, for: kind)
            do { try self.applyRemoteConfiguration(next) } catch { self.issue = error.localizedDescription }
        }
    }

    /// Deletes a service's key and settings.
    func forgetDevice(_ id: UUID) throws {
        try RemoteCredentials.set("", id: id)
        RemoteEndpoint.forget(id)
        var next = remoteConfiguration
        next.remove(id)
        try applyRemoteConfiguration(next)
    }

    var running: Bool { monitoringSystem || !active.isEmpty || !starting.isEmpty }
    private func shareActivity() { if library.sessionActive != running { library.sessionActive = running } }
    var hasSelectedSources: Bool { includeSystem || !selected.isEmpty || !selectedInputs.isEmpty }
    var canStart: Bool { hasSelectedSources || automaticCaptions }
    /// Captions that start by themselves take up the screen once there is something to read.
    var captionLanes: [UInt64] {
        active.keys.filter { id in
            guard latest[id] == nil, let source = audioObjectForTrack[id], automaticSources.contains(source) else { return true }
            return playback.isRequested(source)
        }.sorted()
    }
    /// The apps whose captions started by themselves.
    var automaticApplications: [AudioApplication] {
        Set(automaticSources.compactMap { enrolled[$0]?.application }).sorted { $0.name < $1.name }
    }
    /// True when every active automatic track is currently being skipped as music with no visible captions yet.
    var isSkippingMusic: Bool {
        !active.isEmpty && captionLanes.isEmpty && active.keys.allSatisfy { musicSuppressedTracks.contains($0) }
    }
    /// Apps/processes explicitly blacklisted from Automatic Captions (`.never`).
    var automaticBlacklist: [String] {
        automaticRules.filter { $0.value == .never }.keys.sorted()
    }
    func automaticRule(forKey key: String) -> AutomaticPlayback.Rule? {
        if let exact = automaticRules[key] { return exact }
        return automaticRules.first { $0.key.caseInsensitiveCompare(key) == .orderedSame }?.value
    }
    func isGloballyExcluded(ruleKey key: String) -> Bool {
        blocked.contains { $0.caseInsensitiveCompare(key) == .orderedSame }
    }

    struct RunningApplicationOption: Identifiable, Hashable {
        let bundleID: String
        let name: String
        let path: String
        var id: String { bundleID }
    }

    /// Regular macOS apps currently open (even if silent right now), for quick blacklist/rule selection.
    func runningApplications() -> [RunningApplicationOption] {
        let own = Bundle.main.bundleIdentifier?.lowercased() ?? "app.patter.mac"
        var seen = Set<String>()
        return NSWorkspace.shared.runningApplications.compactMap { app -> RunningApplicationOption? in
            guard app.activationPolicy == .regular,
                  let id = app.bundleIdentifier, !id.isEmpty,
                  id.lowercased() != own,
                  seen.insert(id.lowercased()).inserted else { return nil }
            let name = app.localizedName ?? id
            return RunningApplicationOption(bundleID: id, name: name, path: app.bundleURL?.path ?? "")
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func refresh() {
        guard !readingCatalog else { return }
        readingCatalog = true
        playbackChanged = false
        let enumerate = enumerateSources
        let enumerateHardwareInputs = enumerateInputs
        let readWake = playbackObserver == nil ? nil : readDisplayWake
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                (Result { try enumerate() }, Result { try enumerateHardwareInputs() }, readWake?() ?? [])
            }.value
            guard let self else { return }
            self.readingCatalog = false
            switch snapshot.0 {
            case .success(let items):
                self.applyCatalog(items)
                if self.monitoringSystem { self.enrollSystemSources() }
                self.followPlayback(displayAwake: snapshot.2)
            case .failure(let error):
                self.issue = error.localizedDescription
                if let failure = error as? AudioCaptureError, case .permission = failure { self.stopSystemMonitoring() }
            }
            if case .success(let devices) = snapshot.1 {
                self.applyInputDevices(devices)
            }
            // This snapshot can predate an event that arrived while it was read.
            if self.playbackChanged { self.refresh() }
        }
    }

    private func applyInputDevices(_ devices: [AudioInputDevice]) {
        if devices != inputDevices { inputDevices = devices }
        let current = Dictionary(uniqueKeysWithValues: devices.map { ($0.id, $0) })
        var picks = selectedInputs.filter { key, previous in
            guard let fresh = current[key] else { return false }
            return fresh.uid == previous.uid
        }
        if !running {
            for device in devices where preferredInputUIDs.contains(device.uid) {
                picks[device.id] = device
            }
        }
        if picks != selectedInputs { selectedInputs = picks }
    }

    private func applyCatalog(_ items: [AudioProcessSource]) {
        if items != sources { sources = items }
        let current = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        var picks = selected.filter { key, previous in
            guard let fresh = current[key] else { return false }
            return fresh.pid == previous.pid && fresh.processStart == previous.processStart && !isBlocked(fresh)
        }
        if !running {
            let available = Dictionary(grouping: sources.filter { !$0.bundleID.isEmpty }, by: \.bundleID)
            for bundle in preferredBundles {
                guard let matches = available[bundle], matches.count == 1, let source = matches.first,
                      AudioSourceCatalog.policyIdentity(source) == bundle, !isBlocked(source) else { continue }
                picks[source.id] = source
            }
        }
        if picks != selected { selected = picks }
    }

    func identity(_ source: AudioProcessSource) -> String {
        if let owner = AudioSourceCatalog.policyIdentity(source) { return owner }
        if !source.bundleID.isEmpty { return source.bundleID }
        if !source.processName.isEmpty { return AudioSourceCatalog.processRule(for: source.processName) }
        return "pid:\(source.pid)@\(source.processStart)"
    }
    func isBlocked(_ source: AudioProcessSource) -> Bool {
        guard !blocked.isEmpty else { return false }
        return AudioSourceCatalog.isBlocked(source, owner: AudioSourceCatalog.policyIdentity(source), by: blocked)
    }
    func exclude(_ source: AudioProcessSource) {
        exclude(identity(source))
    }
    @discardableResult
    func excludeRule(rawInput: String) -> Bool {
        guard let normalized = AudioSourceCatalog.normalizeRuleInput(rawInput) else { return false }
        exclude(normalized)
        return true
    }
    func chooseExcludedApplications() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.prompt = l("Exclude", "排除")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let identifier = Bundle(url: url)?.bundleIdentifier, !identifier.isEmpty {
                exclude(identifier)
            } else { issue = l("Could not identify this application.", "无法识别此应用。") }
        }
    }
    func exclude(_ identifier: String) {
        let existing = blocked.filter { $0.caseInsensitiveCompare(identifier) == .orderedSame }
        existing.forEach { blocked.remove($0) }
        blocked.insert(identifier)
        var affected = Set<UInt64>()
        for item in Array(selected.values) + Array(enrolled.values) {
            let owner = enrolledOwners[item.id] ?? AudioSourceCatalog.policyIdentity(item)
            guard AudioSourceCatalog.isBlocked(item, owner: owner, by: blocked) else { continue }
            selected.removeValue(forKey: item.id)
            if enrolled[item.id] != nil {
                for (track, object) in audioObjectForTrack where object == item.id {
                    affected.insert(track)
                    latest.removeValue(forKey: track)
                    if focused == track { focused = nil }
                }
            }
        }
        excludedWhileActive.formUnion(affected)
        if !affected.isEmpty {
            pipeline.exclude(affected)
            onCaption?()
        }
        screenTranslation.stop()
        if identifier.lowercased().hasPrefix("com.google.chrome") { BrowserIntegration.stopSessions() }
        preferredBundles.remove(identifier)
        UserDefaults.standard.set(Array(preferredBundles), forKey: "preferredAudioApps")
        UserDefaults.standard.set(Array(blocked.filter { !$0.hasPrefix("pid:") }), forKey: "excludedSources")
        followPlayback(displayAwake: displayAwake)
    }
    func allow(_ id: String) {
        let matching = blocked.filter { $0.caseInsensitiveCompare(id) == .orderedSame }
        matching.forEach { blocked.remove($0) }
        UserDefaults.standard.set(Array(blocked.filter { !$0.hasPrefix("pid:") }), forKey: "excludedSources")
        playback.reconsider(id)
        if monitoringSystem { enrollSystemSources() }
        followPlayback(displayAwake: displayAwake)
    }

    func toggle(_ source: AudioProcessSource) {
        if selected[source.id] != nil || enrolled[source.id] != nil {
            preferredBundles.remove(source.bundleID)
            selected.removeValue(forKey: source.id)
            omitted.insert(instance(source))
            stopTracks(of: source.id)
        } else if !isBlocked(source) {
            omitted.remove(instance(source))
            selected[source.id] = source
            if !source.bundleID.isEmpty, AudioSourceCatalog.policyIdentity(source) == source.bundleID,
               sources.filter({ $0.bundleID == source.bundleID }).count == 1 {
                preferredBundles.insert(source.bundleID)
            }
            if running { start([source]) }
        }
        UserDefaults.standard.set(Array(preferredBundles), forKey: "preferredAudioApps")
    }

    func isEnrolled(_ source: AudioProcessSource) -> Bool { enrolled[source.id] != nil }
    func independentChannels(_ source: AudioProcessSource) -> Bool { stereoInstances.contains(instance(source)) }
    func setIndependentChannels(_ enabled: Bool, for source: AudioProcessSource) {
        guard !isEnrolled(source), !isBlocked(source) else { return }
        let key = instance(source)
        if enabled { stereoInstances.insert(key) } else { stereoInstances.remove(key) }
    }
    func isFileTrack(_ id: UInt64) -> Bool {
        id > UInt32.max && audioObjectForTrack[id] == nil && inputDeviceForTrack[id] == nil
    }
    func channelLanes(_ source: AudioProcessSource) -> [ProcessAudioLane] {
        guard independentChannels(source) else { return [] }
        return ProcessAudioLane.lanes(for: source.id, stereo: true).filter { audioObjectForTrack[$0.id] != nil }
    }

    func toggleInput(_ device: AudioInputDevice) {
        if selectedInputs[device.id] != nil || enrolledInputs[device.id] != nil {
            preferredInputUIDs.remove(device.uid)
            selectedInputs.removeValue(forKey: device.id)
            for (track, object) in inputDeviceForTrack where object == device.id { pipeline.stop(track) }
        } else {
            selectedInputs[device.id] = device
            preferredInputUIDs.insert(device.uid)
            if running { enrollInputs([device]) }
        }
        UserDefaults.standard.set(Array(preferredInputUIDs), forKey: "preferredAudioInputs")
    }
    func isInputEnrolled(_ device: AudioInputDevice) -> Bool { enrolledInputs[device.id] != nil }
    func independentChannels(_ device: AudioInputDevice) -> Bool {
        device.channelCount >= 2 && stereoInputUIDs.contains(device.uid)
    }
    func setIndependentChannels(_ enabled: Bool, for device: AudioInputDevice) {
        guard !isInputEnrolled(device), device.channelCount >= 2 else { return }
        if enabled { stereoInputUIDs.insert(device.uid) } else { stereoInputUIDs.remove(device.uid) }
    }
    func inputChannelLanes(_ device: AudioInputDevice) -> [AudioInputLane] {
        guard independentChannels(device) else { return [] }
        return AudioInputLane.lanes(for: device.id, stereo: true).filter { inputDeviceForTrack[$0.id] != nil }
    }

    private func stopTracks(of source: UInt32) {
        for (track, object) in audioObjectForTrack where object == source { pipeline.stop(track) }
    }
    private func instance(_ s: AudioProcessSource) -> String { "\(s.id)-\(s.pid)-\(s.processStart)" }
    private func modelsAvailable(for locations: [StageLocations], showingPage: Bool = true) -> Bool {
        library.refresh()
        guard locations.allSatisfy({ ($0.asr != nil || library.ready.contains("asr")) &&
            (target.isEmpty || $0.mt != nil || library.ready.contains("mt")) }) else {
            if showingPage { page = .models }
            issue = l("Download the models for this session first.", "请先下载本次会话需要的模型。")
            return false
        }
        return true
    }
    func start(_ picks: [AudioProcessSource]? = nil) {
        if picks == nil && !hasSelectedSources && automaticCaptions { startWhatIsPlaying(); return }
        let picksForSession = (picks ?? Array(selected.values)).filter { !isBlocked($0) }
        let inputsForSession = picks == nil ? Array(selectedInputs.values) : []
        var locations = picksForSession.map { remoteConfiguration.overrides[identity($0)] ?? remoteConfiguration.stages }
        if !inputsForSession.isEmpty {
            locations += inputsForSession.map { remoteConfiguration.overrides["input:\($0.uid)"] ?? remoteConfiguration.stages }
        }
        guard modelsAvailable(for: locations.isEmpty ? [remoteConfiguration.stages] : locations) else { return }
        issue = nil
        if picks == nil && includeSystem && !monitoringSystem {
            monitoringSystem = true
            onActivity?(!active.isEmpty)
            omitted.removeAll()
            systemAttempts.removeAll()
            systemTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.scanSystem() }
            }
        }
        enroll(picksForSession)
        enrollInputs(inputsForSession)
        if picks == nil && monitoringSystem { scanSystem() }
    }

    private func enrollInputs(_ devices: [AudioInputDevice]) {
        let candidates = devices.filter { enrolledInputs[$0.id] == nil }
        guard !candidates.isEmpty else { return }
        let locations = candidates.map { remoteConfiguration.overrides["input:\($0.uid)"] ?? remoteConfiguration.stages }
        guard modelsAvailable(for: locations) else { return }
        var routes = [UInt64: InferenceRoute]()
        do {
            for device in candidates {
                routes[AudioInputLane.inputBase | UInt64(device.id)] = try remoteConfiguration.route(source: "input:\(device.uid)")
            }
        } catch { issue = error.localizedDescription; return }
        let stereo = Set(candidates.filter(independentChannels).map(\.id))
        for device in candidates {
            enrolledInputs[device.id] = device
            for lane in AudioInputLane.lanes(for: device.id, stereo: stereo.contains(device.id)) {
                inputDeviceForTrack[lane.id] = device.id
                starting.insert(lane.id)
            }
        }
        onActivity?(!active.isEmpty)
        pipeline.startInputs(candidates, models: ModelLibrary.root, translation: target.isEmpty ? nil : target,
                             alternateTranslation: effectiveAlternateTarget,
                             routes: routes, stereoDevices: stereo)
    }
    private func scanSystem() {
        guard monitoringSystem else { return }
        refresh()
    }

    private func enrollSystemSources() {
        let allowed = AudioSourceCatalog.systemSelection(from: sources, excluding: blocked, claimed: Set(enrolled.keys))
        let additions = allowed.filter { !omitted.contains(instance($0)) && systemAttempts.insert(instance($0)).inserted }
        enroll(additions)
    }
    private func enroll(_ list: [AudioProcessSource], automatic: Bool = false) {
        let candidates = list.filter { enrolled[$0.id] == nil }
        guard !candidates.isEmpty else { return }
        let locations = candidates.map { remoteConfiguration.overrides[identity($0)] ?? remoteConfiguration.stages }
        guard modelsAvailable(for: locations, showingPage: !automatic) else { return }
        var routes = [UInt64:InferenceRoute]()
        do {
            for source in candidates {
                routes[UInt64(source.id)] = try remoteConfiguration.route(source:identity(source))
            }
        } catch { issue = error.localizedDescription; return }
        let list = candidates.filter { source in
            guard BrowserCaptureLease.isChrome(source) else { return true }
            do {
                if chromeLease == nil { chromeLease = try BrowserCaptureLease.acquireNative(in: chromeLeaseDirectory) }
                chromeSources.insert(source.id)
                return true
            } catch {
                systemAttempts.remove(instance(source))
                if automatic ? playback.isRequested(source.id) : !monitoringSystem || selected[source.id] != nil {
                    issue = error.localizedDescription
                }
                return false
            }
        }
        guard !list.isEmpty else { return }
        let stereo = Set(list.filter(independentChannels).map(\.id))
        let musicFiltered: Set<UInt32> = automatic && skipAutomaticMusic
            ? Set(list.filter { !playback.isRequested($0.id) }.map(\.id))
            : []
        for source in list {
            enrolled[source.id] = source
            if automatic { automaticSources.insert(source.id) }
            enrolledOwners[source.id] = AudioSourceCatalog.policyIdentity(source)
            for lane in ProcessAudioLane.lanes(for: source.id, stereo: stereo.contains(source.id)) {
                audioObjectForTrack[lane.id] = source.id
                starting.insert(lane.id)
            }
        }
        onActivity?(!active.isEmpty)
        pipeline.start(list, models: ModelLibrary.root, translation: target.isEmpty ? nil : target,
                       alternateTranslation: effectiveAlternateTarget, routes:routes, stereoSources:stereo,
                       musicFilteredSources: musicFiltered)
    }

    func addFiles(_ files: [URL], independentChannels: Bool = false) {
        guard !files.isEmpty, modelsAvailable(for:[remoteConfiguration.stages]) else { return }
        let route: InferenceRoute
        do { route = try remoteConfiguration.route() } catch { issue = error.localizedDescription; return }
        issue = nil
        do {
            let inputs = try files.map { url -> (URL, [Int?]) in
                if independentChannels { return (url, try FileAudioTrack.independentChannels(in: url).map { Optional($0) }) }
                return (url, [nil])
            }
            let count = inputs.reduce(0) { $0 + $1.1.count }
            guard UInt64(count) < ProcessAudioLane.rightChannelBase - fileSequence else {
                throw PatterError(l("Restart Patter before adding more recordings.", "请重新启动 Patter 后再添加录音。"))
            }
            let start = DispatchTime.now().uptimeNanoseconds
            for (url, channels) in inputs {
                for channel in channels {
                    fileSequence += 1
                    starting.insert(fileSequence)
                    pipeline.startFile(url, id: fileSequence, models: ModelLibrary.root, translation: target.isEmpty ? nil : target,
                                       alternateTranslation: effectiveAlternateTarget,
                                       route: route, channel: channel, startNS: start)
                }
            }
        } catch { issue = error.localizedDescription }
    }

    func applyRemoteConfiguration(_ updated: RemoteConfiguration) throws {
        var changed = [UInt64: InferenceRoute]()
        var requirements = [StageLocations]()
        for id in Set(active.keys).union(starting) {
            let source = audioObjectForTrack[id].flatMap { enrolled[$0] }.map(identity)
                ?? inputDeviceForTrack[id].flatMap { enrolledInputs[$0] }.map { "input:\($0.uid)" }
            let previous = source.flatMap { remoteConfiguration.overrides[$0] } ?? remoteConfiguration.stages
            let next = source.flatMap { updated.overrides[$0] } ?? updated.stages
            if previous != next {
                requirements.append(next)
                changed[id] = try updated.route(source: source)
            }
        }
        if !requirements.isEmpty, !modelsAvailable(for: requirements) {
            throw PatterError(issue ?? l("Download the required local model.", "请先下载所需的本地模型。"))
        }
        try updated.save()
        for kind in ["mt", "asr"] {
            if let device = updated.device(for: kind), device.id != remoteConfiguration.device(for: kind)?.id { library.keepCurrent(kind) }
        }
        remoteConfiguration = updated
        if !changed.isEmpty { pipeline.changeRoutes(changed) }
    }

    func translateText(_ text:String, to target:String) async throws -> String {
        try await TextTranslationService.shared.translate(text, to:target)
    }
    func translateTextBatch(_ texts: [String], to target: String) async throws -> [String] {
        try await TextTranslationService.shared.translateBatch(texts, to: target)
    }
    func chooseFiles(independentChannels: Bool = false) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio]
        if independentChannels {
            panel.message = l("Choose recordings with a separate speaker on each channel.", "请选择每位说话人单独录在一个声道的文件。")
        }
        if panel.runModal() == .OK { addFiles(panel.urls, independentChannels: independentChannels) }
    }
    private func stopSystemMonitoring() {
        let wasMonitoring = monitoringSystem
        monitoringSystem = false
        systemTimer?.invalidate()
        systemTimer = nil
        if wasMonitoring { onActivity?(!active.isEmpty) }
    }
    func stopAll() {
        BrowserIntegration.stopSessions()
        if playbackObserver != nil { playback.stopAll(at: clock()) }
        stopSystemMonitoring()
        pipeline.stopAll()
        followPlayback(displayAwake: displayAwake)
        if active.isEmpty { onActivity?(false) }
    }
    func clearTranscript() {
        guard !running else { return }
        captions.removeAll(); committed.removeAll(); latest.removeAll()
        trimmedSegments.removeAll(); trimmedLines = 0; transcriptOrigin = nil
    }
    private func trimTranscript() {
        guard captions.count > transcriptLimit else { return }
        let count = max(1, transcriptLimit / 40)
        for line in captions.prefix(count) {
            committed.remove(line.id)
            if activeEpochs[line.sourceID] == line.id.epoch {
                trimmedSegments[line.sourceID] = max(trimmedSegments[line.sourceID] ?? 0, line.id.segment)
            }
        }
        captions.removeFirst(count)
        trimmedLines += count
    }
    private func archiveFinal(_ line: Caption, updateOnly: Bool) {
        guard saveTranscripts(), deletedArchiveSession != archiveSession.uuidString else { return }
        archive.append(line, session: archiveSession, date: archiveDate, updateOnly: updateOnly) { [weak self] error in
            self?.issue = l("Transcript history", "转写历史") + " · " + error.localizedDescription
        }
    }
    func deleteArchivedSession(_ id: String) async throws {
        if archiveSession.uuidString == id { deletedArchiveSession = id }
        do { try await archive.delete(id) }
        catch {
            if deletedArchiveSession == id { deletedArchiveSession = nil }
            throw error
        }
    }
    private func present(_ line: Caption) {
        var display = line
        // Streaming ASR can extend “The library.” to “The library opens…”.
        // Hold the visible translation through the decoder restart, but never
        // across a correction, a speaker change, or a new segment.
        if line.translationPending, let prior = latest[line.sourceID], prior.id == line.id,
           prior.speakerTurns.count <= 1, line.speakerTurns.count <= 1,
           prior.speakerTurns.first?.speakers == line.speakerTurns.first?.speakers ||
               (prior.speakerTurns.isEmpty && line.speakerTurns.first?.text == line.text),
           let visible = prior.retainedTranslation ?? prior.translation, !visible.isEmpty, visible != prior.text,
           visible != line.translation, visible.hasPrefix(line.translation ?? "") {
            var prefix = prior.text[...]
            while let c = prefix.last, c.isWhitespace || ".!?…。！？,，".contains(c) { prefix.removeLast() }
            if !prefix.isEmpty && line.text.hasPrefix(prefix) {
                let next = line.text.dropFirst(prefix.count).first
                // "can" → "cannot" is a revision within a word.
                let revisedWord = prefix.last?.isASCII == true && prefix.last?.isLetter == true
                    && next?.isASCII == true && next?.isLetter == true
                if !revisedWord { display.retainedTranslation = visible }
            }
        }
        latest[line.sourceID] = display
        if let source = audioObjectForTrack[line.sourceID] { playback.heard(source, at: clock()) }
        onCaption?()
    }

    private func receive(_ event: PipelineEvent) {
        switch event {
        case let .started(id, epoch, name):
            guard !excludedWhileActive.contains(id) else { return }
            if active.isEmpty {
                archiveSession = UUID(); archiveDate = Date(); deletedArchiveSession = nil
                if let source = audioObjectForTrack[id], automaticSources.contains(source) { issue = nil }
            }
            if activeEpochs[id] != epoch { latest.removeValue(forKey: id); trimmedSegments.removeValue(forKey: id) }
            musicSuppressedTracks.remove(id)
            starting.remove(id); active[id] = name
            activeEpochs[id] = epoch
            onActivity?(true)
        case let .stopped(id, epoch):
            guard excludedWhileActive.remove(id) != nil || activeEpochs[id] == epoch else { return }
            activeEpochs.removeValue(forKey: id)
            trimmedSegments.removeValue(forKey: id)
            musicSuppressedTracks.remove(id)
            starting.remove(id); active.removeValue(forKey: id); latest.removeValue(forKey: id)
            if let key = audioObjectForTrack.removeValue(forKey: id), !audioObjectForTrack.values.contains(key) {
                let source = enrolled.removeValue(forKey: key)
                enrolledOwners.removeValue(forKey: key)
                chromeSources.remove(key)
                if chromeSources.isEmpty { chromeLease = nil }
                if let source { leavePlayback(source) }
            }
            if let key = inputDeviceForTrack.removeValue(forKey: id), !inputDeviceForTrack.values.contains(key) {
                enrolledInputs.removeValue(forKey: key)
            }
            if focused == id { focused = nil }
            onActivity?(!active.isEmpty)
        case .preview(let line):
            guard !excludedWhileActive.contains(line.sourceID), activeEpochs[line.sourceID] == line.id.epoch, !committed.contains(line.id),
                  trimmedSegments[line.sourceID].map({ line.id.segment > $0 }) ?? true else { return }
            if let existing = latest[line.sourceID], existing.id.epoch == line.id.epoch {
                guard existing.id.segment <= line.id.segment else { return }
                // A longer audio window can replay the same segment from the first word.
                if existing.id == line.id {
                    guard existing.end <= line.end else { return }
                    if line.translation == nil, line.text != existing.text, existing.text.hasPrefix(line.text) { return }
                }
            }
            present(line)
        case .emptyFinal(let key):
            guard activeEpochs[key.source] == key.epoch, latest[key.source]?.id == key,
                  !committed.contains(key) else { return }
            var previous = captions.last { $0.sourceID == key.source && $0.id.epoch == key.epoch }
            previous?.translationPending = false
            latest[key.source] = previous
            if captionLanes.isEmpty { onCaption?() }
        case .caption(let live):
            let id = live.id
            guard !excludedWhileActive.contains(live.sourceID), activeEpochs[live.sourceID] == id.epoch else { return }
            // MT can publish every two tokens. Only the panel follows those updates.
            // The transcript and SQLite keep the final original until MT finishes.
            if live.translationPending, live.translation != nil {
                if let current = latest[live.sourceID], current.id == id, current.translationPending {
                    present(live)
                }
                return
            }
            var line = live
            line.translationPending = false
            if let floor = trimmedSegments[line.sourceID], line.id.segment <= floor {
                if line.translation != nil { archiveFinal(line, updateOnly: true) }
                return
            }
            let origin = min(line.timelineOrigin ?? line.start, line.start)
            transcriptOrigin = min(transcriptOrigin ?? origin, origin)
            let isNew = committed.insert(line.id).inserted
            if !isNew {
                // The original is already durable in the session. A later MT reply
                // enriches that row in place and a repeated original cannot erase it.
                guard line.translation != nil else {
                    // A failed translation leaves the committed original as the only line.
                    if !live.translationPending, let current = latest[line.sourceID], current.id == id,
                       current.translationPending { present(line) }
                    return
                }
                guard let row = captions.lastIndex(where: { $0.id == line.id }) else { return }
                captions[row] = line
            } else if let last = captions.last, line.start < last.start {
                captions.insert(line, at: captions.firstIndex { $0.start > line.start } ?? captions.endIndex)
            } else { captions.append(line) }
            archiveFinal(line, updateOnly: !isNew)
            if latest[line.sourceID].map({ $0.id.segment <= line.id.segment }) ?? true {
                present(live)
            }
            trimTranscript()
        case let .interrupted(id, name, error):
            // A broken automatic capture reconnects. Speak up only when that does not help.
            let retrying = audioObjectForTrack[id].map { automaticSources.contains($0) && playback.failed($0, at: clock()) } ?? false
            if !retrying { issue = name + " · " + error.localizedDescription }
        case let .musicSuppressed(id, suppressed):
            guard active[id] != nil else { return }
            if suppressed {
                musicSuppressedTracks.insert(id)
                // A song after speech must not leave the last spoken line covering the video.
                latest.removeValue(forKey: id)
                if captionLanes.isEmpty { onCaption?() }
            } else {
                musicSuppressedTracks.remove(id)
            }
        case .issue(let message): issue = message
        case .powerMode(let mode): captionPowerMode = mode
        case .sessionFailure(let message): issue = message; stopSystemMonitoring()
        }
    }

    static func timestamp(_ value: UInt64, from start: UInt64) -> String {
        let s = Int((value - min(value, start)) / 1_000_000_000)
        return String(format: "%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

// MARK: - Automatic captions

extension AppState {
    func setAutomaticCaptions(_ enabled: Bool) {
        guard enabled != automaticCaptions else { return }
        if enabled {
            guard modelsAvailable(for: [remoteConfiguration.stages]) else { return }
            issue = nil
        }
        automaticCaptions = enabled
        UserDefaults.standard.set(enabled, forKey: "automaticCaptions")
        if enabled { resumeAutomaticCaptions(); return }
        suspendAutomaticCaptions()
        playback = AutomaticPlayback()
        automaticSources.forEach(stopTracks)
    }

    /// Begin following playback. The observer reports once at the start, so a video that is
    /// already playing counts.
    func resumeAutomaticCaptions() {
        guard automaticCaptions, playbackObserver == nil else { return }
        playbackObserver = observePlayback { [weak self] in
            Task { @MainActor in
                guard let self, self.playbackObserver != nil else { return }
                self.playbackChanged = true
                self.refresh()
            }
        }
    }
    private func suspendAutomaticCaptions() {
        playbackObserver = nil
        playbackCheckGeneration &+= 1
        playbackCheckTask?.cancel()
        playbackCheckTask = nil
        playbackTimer?.invalidate()
        playbackTimer = nil
        holdingPlayback = false
    }

    /// Sleep, a locked screen or another user ends every capture. Unlike Stop, this lets
    /// automatic captions pick up again afterwards.
    func suspendCapture() {
        suspendAutomaticCaptions()
        playback.interrupt(at: clock())
        stopAll()
    }

    func setAutomaticRule(_ rule: AutomaticPlayback.Rule?, for application: String) {
        for key in automaticRules.keys where key.caseInsensitiveCompare(application) == .orderedSame {
            automaticRules.removeValue(forKey: key)
        }
        automaticRules[application] = rule
        let persisted = automaticRules.filter { !$0.key.hasPrefix("pid:") }.mapValues(\.rawValue)
        UserDefaults.standard.set(persisted, forKey: "automaticCaptionRules")
        if rule == .never {
            automaticSources.filter {
                guard let source = enrolled[$0] else { return false }
                return AudioSourceCatalog.matchesRule(application, source: source, owner: enrolledOwners[$0])
            }.forEach(stopTracks)
        } else {
            playback.reconsider(application)
        }
        followPlayback(displayAwake: displayAwake)
    }
    @discardableResult
    func setAutomaticRule(_ rule: AutomaticPlayback.Rule?, forRuleInput rawInput: String) -> Bool {
        guard let normalized = AudioSourceCatalog.normalizeRuleInput(rawInput) else { return false }
        setAutomaticRule(rule, for: normalized)
        return true
    }
    func chooseAutomaticApplications(rule: AutomaticPlayback.Rule = .always) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.prompt = rule == .never ? l("Blacklist", "加入黑名单") : l("Add", "添加")
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let identifier = Bundle(url: url)?.bundleIdentifier, !identifier.isEmpty {
                setAutomaticRule(rule, for: identifier)
            } else { issue = l("Could not identify this application.", "无法识别此应用。") }
        }
    }

    private func syncAutomaticMusicFilters() {
        let automaticTracks = Set(audioObjectForTrack.compactMap { trackID, sourceID in
            automaticSources.contains(sourceID) && !playback.isRequested(sourceID) ? trackID : nil
        })
        pipeline.setMusicFilter(skipAutomaticMusic, for: automaticTracks)
    }

    /// Captions the user starts for a Chrome tab replace a capture that started by itself.
    func yieldChrome() { automaticSources.intersection(chromeSources).forEach(stopTracks) }

    /// Start, with nothing selected, captions what is playing now and ends when that does.
    private func startWhatIsPlaying() {
        guard modelsAvailable(for: [remoteConfiguration.stages]) else { return }
        issue = playback.request(at: clock()) ? nil
            : l("No apps are playing audio. Captions start by themselves with the next video or call.",
                "没有正在播放的应用。下次播放视频或通话时，字幕会自动开始。")
        followPlayback(displayAwake: displayAwake)
    }

    private func followPlayback(displayAwake: Set<String>) {
        guard playbackObserver != nil else { return }
        self.displayAwake = displayAwake
        defer {
            if holdingPlayback != playback.isHolding { holdingPlayback = playback.isHolding }
            schedulePlaybackCheck()
        }
        let now = clock()
        // The same sources as System audio, except what it or the user captures already.
        let claimed = Set(enrolled.keys).subtracting(automaticSources)
        let playing = AudioSourceCatalog.systemSelection(from: sources, excluding: blocked, claimed: claimed)
        let calling = Set(sources.filter(\.isRunningInput).compactMap { $0.application?.bundleID })
        let rules = automaticRules
        let change = playback.update(playing, at: now) { source in
            AutomaticPlayback.signal(for: source, rule: AutomaticPlayback.rule(for: source, in: rules),
                                     awake: displayAwake, calling: calling)
        }
        // System audio captions the rest. Keep track of what the user left out, so that Stop
        // covers it as well.
        guard !monitoringSystem else { return }
        change.ended.forEach(stopTracks)
        // A source that only just stopped can still be handing back its tap.
        for source in change.started where enrolled[source.id] != nil { playback.postpone(source.id, until: now + 0.5) }
        let ready = change.started.filter { enrolled[$0.id] == nil }
        enroll(ready, automatic: true)
        // A model is missing or Chrome already captions a tab. Try again with the next playback.
        for source in ready where enrolled[source.id] == nil { playback.stop(source, at: now) }
    }

    /// Core Audio announces sound that starts or stops. A video claiming the display and the
    /// passing of time go unannounced.
    private func schedulePlaybackCheck() {
        playbackCheckGeneration &+= 1
        playbackCheckTask?.cancel()
        playbackCheckTask = nil
        playbackTimer?.invalidate()
        playbackTimer = nil
        guard !monitoringSystem else { return }
        // A call opens the microphone before its sound, which can join without an event.
        let joining = sources.contains { $0.isRunningInput && !$0.isRunningOutput && $0.application != nil }
        guard let delay = [playback.nextCheck(at: clock()), joining ? 5 : nil].compactMap({ $0 }).min() else { return }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkPlayback(rereading: joining) }
        }
        timer.tolerance = delay / 10
        RunLoop.main.add(timer, forMode: .common)
        playbackTimer = timer
    }
    private func checkPlayback(rereading: Bool) {
        if rereading { refresh(); return }
        let generation = playbackCheckGeneration
        let readWake = readDisplayWake
        playbackCheckTask = Task { [weak self] in
            let awake = await Task.detached(priority: .utility) { () -> Set<String>? in
                guard !Task.isCancelled else { return nil }
                return readWake()
            }.value
            guard let self, !Task.isCancelled, self.playbackCheckGeneration == generation, let awake else { return }
            self.followPlayback(displayAwake: awake)
        }
    }

    /// A capture that ended without this policy asking was stopped by the user, or by a fault that
    /// was already reported. Starting it again at once would be wrong either way.
    private func leavePlayback(_ source: AudioProcessSource) {
        let automatic = automaticSources.remove(source.id) != nil
        guard playbackObserver != nil else { return }
        if !automatic || playback.isCaptioning(source.id) { playback.stop(source, at: clock()) }
        followPlayback(displayAwake: displayAwake)
    }
}
