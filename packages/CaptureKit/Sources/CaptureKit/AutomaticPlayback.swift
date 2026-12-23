import Foundation

/// Decides when captions start and stop by themselves. It sees what is playing and a clock,
/// and touches neither Core Audio nor the interface.
public struct AutomaticPlayback {
    /// What a playing source appears to be.
    public enum Signal: Int, Comparable, Sendable {
        /// Music, a game, or an app the user ruled out.
        case ignored
        /// Sound alone: a podcast, an alert, or a video about to announce itself.
        case unknown
        /// A call, or an app the user wants captioned whenever it makes a sound.
        case sound
        /// A video is on screen.
        case video
        public static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }
    }

    /// The user's choice for one app or process. Without one, its videos and calls are captioned.
    public enum Rule: String, Sendable, Identifiable {
        case always, never
        public var id: String { rawValue }
    }

    /// Long enough to skip an alert, short enough to catch the start of a call.
    static let settle: TimeInterval = 2
    /// Pausing, buffering or moving to the next episode stays the same playback for this long.
    static let gap: TimeInterval = 30
    /// Sound that goes on without a video or speech, such as music after a film in the same browser.
    static let speechless: TimeInterval = 120
    /// The same, after the user pressed Start or Stop for this playback.
    static let patience: TimeInterval = 600
    static let retries: [TimeInterval] = [1, 3, 10]

    private struct Playback {
        enum Phase { case waiting, captioning, stopped }
        let source: AudioProcessSource
        var phase = Phase.waiting
        var signal = Signal.unknown
        var began: TimeInterval
        /// The last sign of a video, a call or speech.
        var lastReason: TimeInterval
        var silentSince: TimeInterval?
        var captionedSince: TimeInterval = 0
        /// The user pressed Start. Caption this playback whatever it appears to be.
        var requested = false
        var failures = 0
        var notBefore: TimeInterval = 0

        init(_ source: AudioProcessSource, at now: TimeInterval) {
            self.source = source
            began = now
            lastReason = now
        }
    }
    private var playbacks: [UInt32: Playback] = [:]

    public init() {}

    /// Well-known desktop music players that often omit `public.app-category.music`
    /// or declare a generic category while still holding display assertions (e.g. lyrics/MV views).
    public static let builtInMusicBundleIDs: Set<String> = [
        "com.apple.music",
        "com.spotify.client",
        "com.netease.163music",
        "com.tencent.qqmusicmac",
        "com.tencent.qqmusic",
        "com.kugou.mac",
        "com.kugou.kugoumusic",
        "com.kuwo.mac",
        "com.kuwo.kwplayer",
        "com.luna.music",
        "com.bytedance.luna",
        "com.sodamusic.mac",
        "com.qier222.yesplaymusic",
        "com.electron.yesplaymusic",
        "com.listen1.desktop",
        "cn.toside.music.desktop",
        "com.tidal.desktop",
        "com.qobuz.qobuzdesktop",
        "com.deezer.deezer-desktop",
        "com.amazon.music",
        "com.github.th-ch.youtube-music",
        "sh.cider.electron",
        "sh.cider.cider",
        "com.audirvana.audirvana",
        "com.audirvana.audirvana-studio",
        "com.audirvana.audirvana-origin",
        "com.roonlabs.roon",
        "com.foobar2000.mac",
        "com.swinsian.swinsian",
        "org.cogx.cog",
        "com.coppertino.vox",
        "com.dopamine.desktop",
        "com.plexamp.plexamp",
        "tv.plex.plexamp",
    ]

    public static func isBuiltInMusic(_ application: AudioApplication) -> Bool {
        if application.category == "public.app-category.music" { return true }
        let id = application.bundleID.lowercased()
        return builtInMusicBundleIDs.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    /// Resolves any matching user rule (by bundle ID or `process:<name>`). `.never` takes precedence.
    public static func rule(for source: AudioProcessSource, in rules: [String: Rule]) -> Rule? {
        var matched: Rule?
        let owner = source.application?.bundleID
        for (key, value) in rules {
            guard AudioSourceCatalog.matchesRule(key, source: source, owner: owner) else { continue }
            if value == .never { return .never }
            matched = value
        }
        return matched
    }

    /// An app's power claim reveals a video and an open microphone reveals a call.
    /// Video players playing audio-only tracks do not claim the display and stay `.unknown`.
    public static func signal(for source: AudioProcessSource, rule: Rule?, awake: Set<String>, calling: Set<String>) -> Signal {
        guard rule != .never, let application = source.application else { return .ignored }
        let category = application.category ?? ""
        if rule == nil, isBuiltInMusic(application) || category.hasSuffix("games") { return .ignored }
        if awake.contains(application.bundleID) { return .video }
        return rule == .always || calling.contains(application.bundleID) ? .sound : .unknown
    }

    /// Takes every source that is playing now and may be captioned. Returns what to start and stop.
    public mutating func update(_ sources: [AudioProcessSource], at now: TimeInterval,
                                signal: (AudioProcessSource) -> Signal) -> (started: [AudioProcessSource], ended: [UInt32]) {
        var started = [AudioProcessSource](), ended = [UInt32]()
        let playing = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, playback) in playbacks {
            let source = playing[id]
            let silent = now - (playback.silentSince ?? now)
            // The HAL can reuse a finished process's number.
            let same = source.map { $0.pid == playback.source.pid && $0.processStart == playback.source.processStart } ?? true
            if same && silent < Self.gap && (source != nil || playback.phase != .waiting || playback.requested) {
                if source == nil { playbacks[id]?.silentSince = playback.silentSince ?? now }
            } else {
                if playback.phase == .captioning { ended.append(id) }
                playbacks.removeValue(forKey: id)
            }
        }
        for source in playing.values.sorted(by: { $0.id < $1.id }) {
            let signal = signal(source)
            var playback = playbacks[source.id] ?? Playback(source, at: now)
            playback.silentSince = nil
            playback.signal = signal
            if signal >= .sound { playback.lastReason = now }
            let idle = now - playback.lastReason
            switch playback.phase {
            case .waiting:
                guard playback.requested || signal == .video || signal == .sound && now - playback.began >= Self.settle,
                      now >= playback.notBefore else { break }
                playback.phase = .captioning
                playback.captionedSince = now
                playback.lastReason = now
                started.append(source)
            case .captioning where idle >= (playback.requested ? Self.patience : Self.speechless):
                ended.append(source.id)
                playback = Playback(source, at: now)
            case .stopped where idle >= Self.patience:
                playback = Playback(source, at: now)
            case .captioning, .stopped: break
            }
            playbacks[source.id] = playback
        }
        return (started, ended)
    }

    /// Core Audio reports every start and stop. This is when something else could change the outcome.
    public func nextCheck(at now: TimeInterval) -> TimeInterval? {
        playbacks.values.compactMap { playback -> TimeInterval? in
            if let silentSince = playback.silentSince { return silentSince + Self.gap - now }
            switch playback.phase {
            case .captioning: return 10
            case .stopped: return 30
            case .waiting:
                if playback.notBefore > now { return playback.notBefore - now }
                if playback.requested { return 0.1 }
                switch playback.signal {
                case .ignored: return nil
                case .sound: return playback.began + Self.settle - now
                // A video usually announces itself just after its sound begins.
                case .unknown, .video: return min(max(now - playback.began, 0.5), 3)
                }
            }
        }.min().map { max($0, 0.1) }
    }

    /// The user pressed Start. Caption the videos and calls that are playing, or failing that other
    /// sound, or failing that music. Returns false when nothing plays.
    public mutating func request(at now: TimeInterval) -> Bool {
        let playing = playbacks.values.filter { $0.silentSince == nil }
        guard let best = playing.map(\.signal).max() else { return false }
        for playback in playing where playback.signal >= min(best, .sound) && playback.phase != .captioning {
            var wanted = Playback(playback.source, at: now)
            wanted.requested = true
            wanted.signal = playback.signal
            playbacks[playback.source.id] = wanted
        }
        return true
    }

    /// The user stopped this source. Leave it alone until this playback ends.
    public mutating func stop(_ source: AudioProcessSource, at now: TimeInterval) {
        var playback = Playback(source, at: now)
        playback.phase = .stopped
        playback.silentSince = playbacks[source.id]?.silentSince
        playback.signal = playbacks[source.id]?.signal ?? .unknown
        playbacks[source.id] = playback
    }

    /// The user pressed Stop, which also covers a source that was about to start.
    public mutating func stopAll(at now: TimeInterval) {
        for playback in playbacks.values where playback.phase == .captioning || playback.requested || playback.signal >= .sound {
            stop(playback.source, at: now)
        }
    }

    /// Captions could not start yet. Try again after a delay.
    public mutating func postpone(_ id: UInt32, until time: TimeInterval) {
        playbacks[id]?.phase = .waiting
        playbacks[id]?.notBefore = time
    }

    /// The capture broke, for example because headphones were connected. Returns false once
    /// retrying has not helped and the user should hear about it.
    public mutating func failed(_ id: UInt32, at now: TimeInterval) -> Bool {
        // Each channel of one source reports the same failure.
        guard var playback = playbacks[id], playback.phase == .captioning else { return true }
        if now - playback.captionedSince >= 60 { playback.failures = 0 }
        guard playback.failures < Self.retries.count else { stop(playback.source, at: now); return false }
        playback.phase = .waiting
        playback.notBefore = now + Self.retries[playback.failures]
        playback.failures += 1
        playbacks[id] = playback
        return true
    }

    /// Sleep or a locked screen ended the captions. The user did not, so they may resume.
    public mutating func interrupt(at now: TimeInterval) {
        for (id, playback) in playbacks {
            if playback.phase == .captioning { playbacks[id]?.phase = .waiting }
            playbacks[id]?.silentSince = playback.silentSince ?? now
        }
    }

    /// The user chose a rule for this app or process, which outweighs an earlier Stop.
    public mutating func reconsider(_ ruleKey: String) {
        playbacks = playbacks.filter {
            $0.value.phase != .stopped
                || !AudioSourceCatalog.matchesRule(ruleKey, source: $0.value.source, owner: $0.value.source.application?.bundleID)
        }
    }

    public mutating func heard(_ id: UInt32, at now: TimeInterval) { playbacks[id]?.lastReason = now }

    public func isCaptioning(_ id: UInt32) -> Bool { playbacks[id]?.phase == .captioning }
    public func isRequested(_ id: UInt32) -> Bool { playbacks[id]?.requested == true }
    /// Something the user stopped is still playing and would otherwise have captions.
    public var isHolding: Bool {
        playbacks.values.contains { $0.phase == .stopped && $0.silentSince == nil && $0.signal != .ignored }
    }
}
