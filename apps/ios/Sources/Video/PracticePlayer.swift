import AVFoundation
import Observation
import UniformTypeIdentifiers
import WebKit

enum PracticeMode: Int, CaseIterable {
    case continuous, repeatLine, pause
    var label: String {
        switch self {
        case .continuous: l("Continuous", "连续播放")
        case .repeatLine: l("Repeat line", "单句循环")
        case .pause: l("Pause after line", "句末暂停")
        }
    }
    var icon: String {
        switch self {
        case .continuous: "list.bullet"
        case .repeatLine: "repeat.1"
        case .pause: "pause.circle"
        }
    }
}

@MainActor @Observable final class PracticePlayer {
    private(set) var file: MediaFile?
    private(set) var video: YouTubeVideo?
    private(set) var av: AVPlayer?
    private(set) var audioOnly = false
    private(set) var pausedAfterLine = false
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var playing = false
    private(set) var ready = false
    private(set) var needsPlayerTap = false
    private(set) var rate: Double = 1
    private(set) var speeds: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    var issue: String?
    var mode = PracticeMode.continuous { didSet { boundary = nil; pausedAfterLine = false } }
    @ObservationIgnored var timeChanged: (() -> Void)?
    @ObservationIgnored private(set) weak var web: WKWebView?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var status: NSKeyValueObservation?
    @ObservationIgnored private var boundary: Range<Double>?
    @ObservationIgnored private var seeking: (to: Double, until: Date)?
    @ObservationIgnored private var route: UUID?
    @ObservationIgnored private var activation: Task<Void, Never>?
    @ObservationIgnored private var fallback: Task<Void, Never>?

    var loaded: Bool { video != nil || file != nil }

    func close() {
        pause()
        fallback?.cancel()
        fallback = nil
        status = nil
        if let observer { av?.removeTimeObserver(observer) }
        observer = nil
        web?.stopLoading()
        web = nil
        av?.replaceCurrentItem(with: nil)
        av = nil
        audioOnly = false
        file = nil
        video = nil
        needsPlayerTap = false
        ready = false
        time = 0
        duration = 0
        rate = 1
        mode = .continuous
        issue = nil
        seeking = nil
        speeds = [0.5, 0.75, 1, 1.25, 1.5, 2]
    }

    func use(_ media: MediaFile, startingAt start: Double = 0) {
        close()
        file = media
        audioOnly = UTType(filenameExtension: media.url.pathExtension)?.conforms(to: .audio) == true
        let current = AVPlayerItem(url: media.url)
        let player = AVPlayer(playerItem: current)
        av = player
        if start.isFinite && start > 0 { seek(start) }
        player.actionAtItemEnd = .pause
        status = current.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.av?.currentItem === item else { return }
                self.ready = item.status == .readyToPlay
                if item.status == .failed { self.issue = l("Can’t play this file.", "无法播放此文件。") }
                if item.duration.seconds.isFinite { self.duration = item.duration.seconds }
                if self.ready, let tracks = try? await item.asset.loadTracks(withMediaType: .video),
                   self.av?.currentItem === item {
                    self.audioOnly = tracks.isEmpty
                }
            }
        }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.08, preferredTimescale: 600),
                                                  queue: .main) { [weak self, weak player] moment in
            Task { @MainActor in
                guard let self, let player, self.av === player else { return }
                self.receive(time: moment.seconds, playing: player.rate > 0)
            }
        }
    }

    func use(_ item: YouTubeVideo, startingAt start: Double? = nil) {
        close()
        video = item
        time = start ?? Double(item.start)
    }

    func attach(_ view: WKWebView) {
        web = view
        speeds = []
        rate = 1
        needsPlayerTap = false
        issue = nil
        ready = false
        playing = false
        fallback?.cancel()
        fallback = Task { [weak self, weak view] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard let self, let view, self.web === view, !self.ready, self.issue == nil else { return }
            self.youtubeUnavailable(view)
        }
    }

    func youtubeUnavailable(_ view: WKWebView, processTerminated: Bool = false) {
        guard web === view else { return }
        fallback?.cancel()
        ready = false
        playing = false
        if processTerminated {
            issue = l("The player stopped.", "播放器已中断。")
            return
        }
        issue = l("Player unavailable. Check your connection.", "播放器未载入，请检查网络。")
    }

    func retryYouTube(at position: Double?) {
        guard video != nil, issue != nil else { return }
        if let position, position.isFinite, position >= 0 { time = position }
        issue = nil
    }

    func detach(_ view: WKWebView) {
        guard web === view else { return }
        fallback?.cancel()
        ready = false
        playing = false
        web = nil
    }

    func youtubeEvent(_ event: Object, from view: WKWebView) {
        guard web === view else { return }
        switch event["type"] as? String {
        case "ready":
            fallback?.cancel()
            issue = nil
            ready = true
            fallthrough
        case "rates":
            guard ready else { return }
            // YouTube can return an empty list until the video is cued.
            if let values = event["rates"] as? [NSNumber] {
                speeds = Set(values.map(\.doubleValue).filter { (0.25...4).contains($0) }).sorted()
            }
            if let speed = event["rate"] as? Double, speeds.contains(speed) { rate = speed }
        case "blocked":
            guard ready else { return }
            playing = false
            seeking = nil
            needsPlayerTap = true
        case "tick":
            guard ready else { return }
            if let length = event["duration"] as? Double, length.isFinite, length > 0, duration != length { duration = length }
            if let speed = event["rate"] as? Double, rate != speed, speeds.contains(speed) { rate = speed }
            if let moment = event["time"] as? Double { receive(time: moment, playing: event["playing"] as? Bool == true) }
        case "offline":
            youtubeUnavailable(view)
        case "error":
            fallback?.cancel()
            ready = false
            playing = false
            let code = event["code"] as? Int ?? 0
            issue = l("This video can’t play here.", "此视频无法在这里播放。") + " (\(code))"
        default: break
        }
    }

    func receive(time seconds: Double, playing: Bool) {
        guard seconds.isFinite, seconds >= 0 else { return }
        // A seek can publish rate zero while AVAudioSession is activating.
        // Keep Pause available so a second tap cancels the pending start.
        guard activation == nil else { return }
        if let seek = seeking, seek.until > Date(), abs(seek.to - seconds) > 0.5 { return }
        seeking = nil
        let previous = time
        // Publish a single clock value after any automatic pause or loop.
        // A tick beyond the boundary must not select the next cue first.
        defer { if previous != time { timeChanged?() } }
        let finishedTrack = self.playing && duration > 0 && abs(duration - seconds) < 0.15
        if self.playing != playing { self.playing = playing }
        if playing && needsPlayerTap { needsPlayerTap = false }
        if playing && pausedAfterLine { pausedAfterLine = false }
        if finishedTrack && !playing && av != nil && mode != .repeatLine {
            AudioRoute.release(route)
            route = nil
        }
        time = seconds
        guard let range = boundary, mode != .continuous else { return }
        let end = duration > 0 ? min(range.upperBound, duration) : range.upperBound
        if end <= range.lowerBound || seconds < range.lowerBound - 0.55 || seconds > end + 0.85 {
            boundary = nil
        } else if (seconds >= end - 0.03 && playing) || (finishedTrack && end == duration) {
            if mode == .repeatLine {
                seek(range.lowerBound)
                play()
            } else {
                pause()
                seek(max(range.lowerBound, end - 0.08))
                pausedAfterLine = true
            }
        }
    }

    func focus(_ entry: Entry) {
        guard let start = entry.start, let end = entry.end, start < end else { return }
        boundary = start..<end
    }

    func replay(_ entry: Entry) {
        guard ready, let start = entry.start else { return }
        focus(entry)
        seek(start)
        play()
    }

    func scrub(to seconds: Double) {
        guard ready, seconds.isFinite, duration > 0 else { return }
        pausedAfterLine = false
        boundary = nil
        seek(max(0, min(seconds, duration)))
    }

    private func seek(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        seeking = (seconds, Date().addingTimeInterval(1.4))
        time = seconds
        if let av { av.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        else { web?.evaluateJavaScript("player.seekTo(\(seconds),true)") }
    }

    func play() {
        guard ready else { return }
        pausedAfterLine = false
        if duration > 0, time >= duration - 0.01 { seek(0) }
        if let av {
            activation?.cancel()
            let id = route ?? UUID()
            route = id
            activation = Task { [weak self] in
                do {
                    try await AudioRoute.shared.begin(.movie, for: id)
                    try Task.checkCancellation()
                    guard let self, self.route == id else { AudioRoute.release(id); return }
                    self.activation = nil
                    av.playImmediately(atRate: Float(self.rate))
                } catch {
                    if self?.route == id && !Task.isCancelled { self?.issue = error.localizedDescription; self?.pause() }
                }
            }
        } else { web?.evaluateJavaScript("player.playVideo()") }
        playing = true
    }

    func pause() {
        activation?.cancel()
        activation = nil
        av?.pause()
        AudioRoute.release(route)
        route = nil
        if ready { web?.evaluateJavaScript("player.pauseVideo()") }
        playing = false
    }

    func setSpeed(_ value: Double) {
        guard speeds.contains(value) else { return }
        if let av {
            av.defaultRate = Float(value)
            if playing && activation == nil { av.rate = Float(value) }
            rate = value
        } else {
            // A requested rate may be declined. Only display a confirmed rate.
            web?.evaluateJavaScript("player.setPlaybackRate(\(value))")
        }
    }
}
