import AVFoundation
import Darwin

/// Opt-in benchmark with real media pacing, the app's production scheduler and its bundled worker.
@MainActor
enum LiveFileBenchmark {
    static func run(_ arguments: [String]) throws {
        let files = arguments.prefix { !$0.hasPrefix("--") }.map { URL(fileURLWithPath: $0) }
        guard (1...8).contains(files.count) else { throw PatterError("Usage: --benchmark-files AUDIO [AUDIO ...] [--to LANGUAGE] [--once natural|cancel] [--details]") }
        var target = "Chinese", modes = files.count > 1 ? [false, true] : [false], detail = false
        var channels = [Int?](repeating: nil, count: files.count)
        var options = arguments.dropFirst(files.count)
        while let option = options.popFirst() {
            switch option {
            case "--to":
                guard let value = options.popFirst() else { throw PatterError("Missing target language") }
                target = value
            case "--once":
                guard let value = options.popFirst(), ["natural", "cancel"].contains(value) else { throw PatterError("Choose natural or cancel") }
                guard value != "cancel" || files.count > 1 else { throw PatterError("Cancel mode needs a second source") }
                modes = [value == "cancel"]
            case "--channels":
                guard let value = options.popFirst() else { throw PatterError("Pass one recorded channel number per input") }
                let fields = value.split(separator: ",", omittingEmptySubsequences: false)
                let numbers = fields.compactMap { Int($0) }
                guard fields.count == files.count, numbers.count == files.count, numbers.allSatisfy({ (1...8).contains($0) }) else {
                    throw PatterError("Choose one channel number between 1 and 8 for each input")
                }
                channels = numbers.map { $0 - 1 }
            case "--details": detail = true
            default: throw PatterError("Unknown benchmark option: " + option)
            }
        }
        // The fixture expects English-to-target translations even if the actual user understands English.
        // The argument domain is process-local and never edits the user's saved preferences.
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var overrides = previous
        overrides["understoodLanguages"] = [String]()
        overrides["nativeLanguage"] = target
        overrides["allowNativeLanguageCaptions"] = true
        defaults.setVolatileDomain(overrides, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        let durations = try files.map { url in
            let file = try AVAudioFile(forReading: url)
            return Double(file.length) / file.processingFormat.sampleRate
        }
        for stopFirst in modes {
            let session = BenchmarkSession(stopFirst: stopFirst, detail: detail)
            try session.run(files: files, target: target, longestFile: durations.max()!, channels: channels)
        }
    }
}

@MainActor
private final class BenchmarkSession {
    private struct Track {
        var hadDraft = false
        var lastDraft: Caption.ID?
        var lastFinal: Caption.ID?
        var finals = 0
        var translations = 0
        var stopped = false
    }

    private let pipeline = LivePipeline()
    private let stopFirst: Bool
    private let detail: Bool
    private var lastSample = -5.0
    private var tracks = [UInt64: Track]()
    private var workers: Set<pid_t> = []
    private var sawWorker = false
    private var stopRequested = false
    private var continued = Set<UInt64>()
    private var problem: String?
    private var startedNS: UInt64 = 0

    init(stopFirst: Bool, detail: Bool) { self.stopFirst = stopFirst; self.detail = detail }

    private var elapsed: Double {
        Double(DispatchTime.now().uptimeNanoseconds - startedNS) / 1e9
    }

    // Each line is independently readable, including when a run fails or is interrupted.
    private func record(_ event: String, _ fields: [String: Any] = [:]) {
        var row = fields
        row["session"] = stopFirst ? "stop_first" : "natural_eof"
        row["event"] = event
        row["wallMs"] = Int((elapsed * 1000).rounded())
        if var data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) {
            data.append(10)
            FileHandle.standardOutput.write(data)
        }
    }

    func run(files: [URL], target: String, longestFile: Double, channels: [Int?]) throws {
        pipeline.onEvent = { [weak self] event in self?.receive(event) }
        // The clock starts immediately before the asynchronous start requests. Callbacks are
        // timed at delivery on the same main run loop that normally updates the subtitle window.
        startedNS = DispatchTime.now().uptimeNanoseconds
        record("session_started", ["target": target, "clockNS": startedNS])
        for (index, file) in files.enumerated() {
            tracks[UInt64(index + 1)] = Track()
            pipeline.startFile(file, id: UInt64(index + 1), models: ModelLibrary.root, translation: target,
                               channel: channels[index], startNS: startedNS)
        }
        defer { pipeline.shutdown() }
        let deadline = longestFile * 4 + 120
        var drainedAt: Double?
        while problem == nil {
            try autoreleasepool {
                CFRunLoopRunInMode(.defaultMode, 0.1, false)
                try observeWorkers()
            }
            if tracks.values.allSatisfy(\.stopped) {
                if workers.isEmpty { break }
                if drainedAt == nil { drainedAt = elapsed }
                if elapsed - drainedAt! > 5 { throw PatterError("Worker still running five seconds after all tracks stopped.") }
            }
            guard elapsed < deadline else { throw PatterError("Timed out waiting for the live file session.") }
        }
        if let problem { throw PatterError(problem) }
        guard sawWorker else { throw PatterError("Did not observe the packaged worker process.") }
        if stopFirst {
            guard stopRequested, continued.count == files.count - 1 else { throw PatterError("A remaining source did not deliver a new final after stopping source 1.") }
        } else {
            guard tracks.values.allSatisfy(\.hadDraft) else { throw PatterError("Expected a draft from each source. Use files with sustained speech.") }
            guard tracks.values.allSatisfy({ $0.finals > 0 && $0.translations > 0 }) else {
                throw PatterError("Each input must contain speech in a language different from the translation target.")
            }
        }
        record("passed", ["workersRemaining": workers.count])
    }

    private func receive(_ event: PipelineEvent) {
        switch event {
        case .started(let source, _, let name):
            record("source_started", ["source": source, "name": name])
        case .stopped(let source, _):
            guard var track = tracks[source] else { return }
            track.stopped = true
            tracks[source] = track
            record("source_stopped", ["source": source, "reason": stopRequested && source == 1 ? "requested" : "eof",
                                      "finals": track.finals, "translations": track.translations])
        case .preview(let caption):
            let source = caption.sourceID
            guard var track = tracks[source], !track.stopped else { problem = "Draft arrived after stop."; return }
            if detail, track.lastDraft != caption.id, !caption.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                record("draft", ["source": source, "segment": caption.id.segment, "startNS": caption.start])
                track.lastDraft = caption.id
            }
            if !track.hadDraft {
                record("first_draft", ["source": source, "segment": caption.id.segment])
                track.hadDraft = true
            }
            tracks[source] = track
        case .caption(let caption):
            let source = caption.sourceID
            guard var track = tracks[source], !track.stopped else { problem = "Final arrived after stop."; return }
            let fields: [String: Any] = ["source": source, "segment": caption.id.segment]
            if track.lastFinal != caption.id {
                if track.finals == 0 { record("first_final_original", fields) }
                if detail {
                    record("original", fields.merging(["startNS": caption.start, "endNS": caption.end,
                           "text": caption.text, "speakers": caption.speakerTurns.flatMap(\.speakers)]) { existing, _ in existing })
                }
                track.lastFinal = caption.id
                track.finals += 1
                if stopFirst && source != 1 && tracks[1]?.stopped == true && continued.insert(source).inserted {
                    record("remaining_source_final", fields)
                }
            }
            if !caption.translationPending, let translation = caption.translation, !translation.isEmpty {
                if track.translations == 0 { record("first_final_translation", fields) }
                if detail { record("translation", fields) }
                track.translations += 1
            }
            tracks[source] = track
            if stopFirst && source == 1 && !stopRequested {
                stopRequested = true
                record("stop_requested", fields)
                pipeline.stop(source)
            }
        case .issue(let error), .sessionFailure(let error):
            problem = error
            record("error", ["message": error])
        case .interrupted(_, let name, let error):
            problem = name + " · " + error.localizedDescription
            record("error", ["message": problem ?? ""])
        case .emptyFinal, .musicSuppressed: break
        case .powerMode(let mode): record("power_mode", ["mode": mode.rawValue])
        }
    }

    /// Only inspect direct children of this benchmark and match the embedded executable.
    private func observeWorkers() throws {
        var children = [pid_t](repeating: 0, count: 32)
        let count = children.withUnsafeMutableBytes { proc_listchildpids(getpid(), $0.baseAddress, Int32($0.count)) }
        guard count >= 0, count < children.count else { throw PatterError("Unable to enumerate benchmark children.") }
        var current = Set<pid_t>()
        for child in children.prefix(Int(count)) {
            var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let size = path.withUnsafeMutableBytes { proc_pidpath(child, $0.baseAddress, UInt32($0.count)) }
            if workers.contains(child) || (size > 0 && URL(fileURLWithPath: String(cString: path)).lastPathComponent == "patter-mlx-worker") {
                current.insert(child)
            }
        }
        for pid in current.subtracting(workers) { record("worker_observed", ["pid": pid]); sawWorker = true }
        for pid in workers.subtracting(current) { record("worker_exited", ["pid": pid]) }
        workers = current
        if detail && elapsed - lastSample >= 2 {
            lastSample = elapsed
            var bytes = [String: UInt64]()
            for pid in current.union([getpid()]) {
                var info = rusage_info_v2()
                let status = withUnsafeMutablePointer(to: &info) { pointer in
                    pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                    }
                }
                if status == 0 { bytes[String(pid)] = info.ri_phys_footprint }
            }
            record("memory", ["processFootprintsBytes": bytes, "appPID": getpid()])
        }
    }
}
