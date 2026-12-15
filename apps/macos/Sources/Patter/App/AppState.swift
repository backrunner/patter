import AppKit
import CaptureKit
import PatterLanguageKit
import SwiftUI

@MainActor
final class AppState: ObservableObject {
    enum Page: String, CaseIterable, Identifiable {
        case sources, transcript, screen
        case captions, languages, models, connections, privacy, updates
        var id: Self { self }
        static let workspace: [Page] = [.sources, .transcript, .screen]
        static let settings: [Page] = [.captions, .languages, .models, .connections, .privacy, .updates]
        var isSettings: Bool { Self.settings.contains(self) }
        var title: String {
            switch self {
            case .sources: return l("Sources", "音频来源")
            case .transcript: return l("Transcript", "转写记录")
            case .screen: return l("Screen translation", "屏幕翻译")
            case .captions: return l("Appearance", "字幕外观")
            case .languages: return l("Languages", "语言")
            case .models: return l("Models", "模型")
            case .connections: return l("Connections", "连接")
            case .privacy: return l("Privacy", "隐私")
            case .updates: return l("Updates", "软件更新")
            }
        }
        var icon: String {
            switch self {
            case .sources: return "waveform"
            case .transcript: return "text.alignleft"
            case .screen: return "viewfinder"
            case .captions: return "captions.bubble"
            case .languages: return "globe"
            case .models: return "square.stack.3d.up"
            case .connections: return "link"
            case .privacy: return "hand.raised"
            case .updates: return "arrow.triangle.2.circlepath"
            }
        }
        /// The settings pane shown by ⌘, and the quick panel's Settings entry: the last one the user visited.
        static var lastSettings: Page {
            guard let page = Page(rawValue: UserDefaults.standard.string(forKey: "settingsPane") ?? ""), page.isSettings else { return .captions }
            return page
        }
    }
    let library = ModelLibrary()
    let pipeline: LivePipeline
    let inferenceHost = InferenceHostController()
    let updater: AppUpdater
    @Published var remoteConfiguration = (try? RemoteConfiguration.load()) ?? RemoteConfiguration()
    let screenTranslation = ScreenTranslation()
    let archive: TranscriptArchive
    private let saveTranscripts: () -> Bool
    private var archiveSession = UUID()
    private var deletedArchiveSession: String?
    private var archiveDate = Date()
    @Published var page: Page? = .sources {
        didSet { if let page, page.isSettings { UserDefaults.standard.set(page.rawValue, forKey: "settingsPane") } }
    }
    @Published var sources: [AudioProcessSource] = []
    @Published var selected: [UInt32: AudioProcessSource] = [:]
    @Published var inputDevices: [AudioInputDevice] = []
    @Published var selectedInputs: [UInt32: AudioInputDevice] = [:]
    @Published var active: [UInt64: String] = [:]
    private var activeEpochs: [UInt64: UInt64] = [:]
    @Published var starting = Set<UInt64>()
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
    @Published private(set) var monitoringSystem = false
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
         pipeline: LivePipeline = LivePipeline(),
         updater: AppUpdater? = nil,
         enableUpdater: Bool = false,
         initialPage: Page = .sources,
         chromeLeaseDirectory: URL = BrowserIntegration.support,
         enumerateSources: @escaping @Sendable () throws -> [AudioProcessSource] = { try AudioSourceCatalog.processes() },
         enumerateInputs: @escaping @Sendable () throws -> [AudioInputDevice] = { try AudioInputCatalog.devices() },
         saveTranscripts: @escaping () -> Bool = { UserDefaults.standard.bool(forKey: "saveTranscripts") }) {
        self.page = initialPage
        self.archive = archive
        self.pipeline = pipeline
        self.updater = updater ?? AppUpdater(enabled: enableUpdater)
        self.chromeLeaseDirectory = chromeLeaseDirectory
        self.enumerateSources = enumerateSources
        self.enumerateInputs = enumerateInputs
        self.transcriptLimit = max(1, transcriptLimit)
        self.saveTranscripts = saveTranscripts
        pipeline.onEvent = { [weak self] event in self?.receive(event) }
    }

    var running: Bool { monitoringSystem || !active.isEmpty || !starting.isEmpty }
    var hasSelectedSources: Bool { includeSystem || !selected.isEmpty || !selectedInputs.isEmpty }

    func refresh() {
        guard !readingCatalog else { return }
        readingCatalog = true
        let enumerate = enumerateSources
        let enumerateHardwareInputs = enumerateInputs
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                (Result { try enumerate() }, Result { try enumerateHardwareInputs() })
            }.value
            guard let self else { return }
            self.readingCatalog = false
            switch snapshot.0 {
            case .success(let items):
                self.applyCatalog(items)
                if self.monitoringSystem { self.enrollSystemSources() }
            case .failure(let error):
                self.issue = error.localizedDescription
                if let failure = error as? AudioCaptureError, case .permission = failure { self.stopSystemMonitoring() }
            }
            if case .success(let devices) = snapshot.1 {
                self.applyInputDevices(devices)
            }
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
        return "pid:\(source.pid)@\(source.processStart)"
    }
    func isBlocked(_ source: AudioProcessSource) -> Bool {
        guard !blocked.isEmpty else { return false }
        return AudioSourceCatalog.isBlocked(source, owner: AudioSourceCatalog.policyIdentity(source), by: blocked)
    }
    func exclude(_ source: AudioProcessSource) {
        exclude(identity(source))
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
    private func exclude(_ identifier: String) {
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
    }
    func allow(_ id: String) {
        blocked.remove(id)
        UserDefaults.standard.set(Array(blocked.filter { !$0.hasPrefix("pid:") }), forKey: "excludedSources")
    }

    func toggle(_ source: AudioProcessSource) {
        if selected[source.id] != nil || enrolled[source.id] != nil {
            preferredBundles.remove(source.bundleID)
            selected.removeValue(forKey: source.id)
            omitted.insert(instance(source))
            for (track, object) in audioObjectForTrack where object == source.id { pipeline.stop(track) }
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

    private func instance(_ s: AudioProcessSource) -> String { "\(s.id)-\(s.pid)-\(s.processStart)" }
    private func modelsAvailable(for locations: [StageLocations]) -> Bool {
        library.refresh()
        guard locations.allSatisfy({ ($0.asr != nil || library.ready.contains("asr")) &&
            (target.isEmpty || $0.mt != nil || library.ready.contains("mt")) }) else {
            page = .models
            issue = l("Download the models for this session first.", "请先下载本次会话需要的模型。")
            return false
        }
        return true
    }
    func start(_ picks: [AudioProcessSource]? = nil) {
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
    private func enroll(_ list: [AudioProcessSource]) {
        let candidates = list.filter { enrolled[$0.id] == nil }
        guard !candidates.isEmpty else { return }
        let locations = candidates.map { remoteConfiguration.overrides[identity($0)] ?? remoteConfiguration.stages }
        guard modelsAvailable(for:locations) else { return }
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
                if !monitoringSystem || selected[source.id] != nil { issue = error.localizedDescription }
                return false
            }
        }
        guard !list.isEmpty else { return }
        let stereo = Set(list.filter(independentChannels).map(\.id))
        for source in list {
            enrolled[source.id] = source
            enrolledOwners[source.id] = AudioSourceCatalog.policyIdentity(source)
            for lane in ProcessAudioLane.lanes(for: source.id, stereo: stereo.contains(source.id)) {
                audioObjectForTrack[lane.id] = source.id
                starting.insert(lane.id)
            }
        }
        onActivity?(!active.isEmpty)
        pipeline.start(list, models: ModelLibrary.root, translation: target.isEmpty ? nil : target,
                       alternateTranslation: effectiveAlternateTarget, routes:routes, stereoSources:stereo)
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
        stopSystemMonitoring()
        pipeline.stopAll()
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
        onCaption?()
    }

    private func receive(_ event: PipelineEvent) {
        switch event {
        case let .started(id, epoch, name):
            guard !excludedWhileActive.contains(id) else { return }
            if active.isEmpty { archiveSession = UUID(); archiveDate = Date(); deletedArchiveSession = nil }
            if activeEpochs[id] != epoch { latest.removeValue(forKey: id); trimmedSegments.removeValue(forKey: id) }
            starting.remove(id); active[id] = name
            activeEpochs[id] = epoch
            onActivity?(true)
        case let .stopped(id, epoch):
            guard excludedWhileActive.remove(id) != nil || activeEpochs[id] == epoch else { return }
            activeEpochs.removeValue(forKey: id)
            trimmedSegments.removeValue(forKey: id)
            starting.remove(id); active.removeValue(forKey: id); latest.removeValue(forKey: id)
            if let key = audioObjectForTrack.removeValue(forKey: id), !audioObjectForTrack.values.contains(key) {
                enrolled.removeValue(forKey: key)
                enrolledOwners.removeValue(forKey: key)
                chromeSources.remove(key)
                if chromeSources.isEmpty { chromeLease = nil }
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
        case .caption(let line):
            guard !excludedWhileActive.contains(line.sourceID), activeEpochs[line.sourceID] == line.id.epoch else { return }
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
                    if !line.translationPending, let current = latest[line.sourceID], current.id == line.id,
                       current.translationPending, current.translation == nil { latest[line.sourceID] = line }
                    return
                }
                guard let row = captions.lastIndex(where: { $0.id == line.id }) else { return }
                captions[row] = line
            } else if let last = captions.last, line.start < last.start {
                captions.insert(line, at: captions.firstIndex { $0.start > line.start } ?? captions.endIndex)
            } else { captions.append(line) }
            archiveFinal(line, updateOnly: !isNew)
            if latest[line.sourceID].map({ $0.id.segment <= line.id.segment }) ?? true {
                present(line)
            }
            trimTranscript()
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
