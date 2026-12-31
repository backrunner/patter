import AVFoundation
import NaturalLanguage
import Observation

/// The comparison is a transcript diff, not a pronunciation score. Keep word
/// order and repeated words, and ignore punctuation and case.
struct SpeechComparison: Equatable {
    let heard: String
    let skipped: [String]

    init(reference: String, heard: String, language: Language) {
        self.heard = heard
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(NLLanguage(rawValue: language.code))
        func words(_ text: String) -> [String] {
            tokenizer.string = text
            var values = [String]()
            tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
                values.append(String(text[range]))
                return values.count < 256
            }
            return values
        }
        let reference = words(reference)
        let a = reference.map(Word.key), b = words(heard).map(Word.key)
        var grid = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in a.indices {
            for j in b.indices {
                grid[i + 1][j + 1] = a[i] == b[j] ? grid[i][j] + 1 : max(grid[i][j + 1], grid[i + 1][j])
            }
        }
        var i = a.count, j = b.count, missing = [String]()
        while i > 0 {
            if j > 0 && a[i - 1] == b[j - 1] { i -= 1; j -= 1 }
            else if j > 0 && grid[i][j - 1] > grid[i - 1][j] { j -= 1 }
            else { missing.append(reference[i - 1]); i -= 1 }
        }
        skipped = missing.reversed()
    }
}

@MainActor @Observable final class ShadowRecording {
    enum State { case idle, preparing, recording, playing, comparing }
    private(set) var state = State.idle
    private(set) var seconds = 0.0
    private(set) var file: MediaFile?
    var comparison: SpeechComparison?
    var problem: String?
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var speaker: AVAudioPlayer?
    @ObservationIgnored private var work: Task<Void, Never>?
    private var id = UUID()

    init(take: MediaFile? = nil) { file = take }

    func record() {
        discard()
        state = .preparing
        let version = id
        work = Task {
            do {
                try await Microphone.permission()
                try Task.checkCancellation()
                try await AudioRoute.shared.begin(.microphone, for: version)
                try Task.checkCancellation()
                let url = URL.temporaryDirectory.appending(path: "Patter-\(UUID().uuidString).wav")
                let file = MediaFile(url, temporary: true)
                let recorder = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVNumberOfChannelsKey: 1,
                    AVSampleRateKey: 16_000, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false
                ])
                self.recorder = recorder
                guard recorder.prepareToRecord() else {
                    throw PatterError(l("Unable to record.", "无法录音。"))
                }
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
                guard recorder.record(forDuration: 60) else {
                    throw PatterError(l("Unable to record.", "无法录音。"))
                }
                self.file = file
                state = .recording
                while recorder.isRecording {
                    seconds = recorder.currentTime
                    try await Task.sleep(for: .milliseconds(100))
                }
                if id == version { stop() }
            } catch { if id == version { stop(); problem = error.localizedDescription } }
        }
    }

    func listen() {
        guard let file, state == .idle else { return }
        let version = id
        state = .playing
        work = Task {
            do {
                try await AudioRoute.shared.begin(.speech, for: version)
                try Task.checkCancellation()
                let player = try AVAudioPlayer(contentsOf: file.url)
                guard player.play() else { throw PatterError(l("Couldn’t play recording.", "无法回放录音。")) }
                speaker = player
                while player.isPlaying && !Task.isCancelled { try await Task.sleep(for: .milliseconds(100)) }
                if version == id { stop() }
            } catch { if version == id { stop(); problem = error.localizedDescription } }
        }
    }

    func compare(_ entry: Entry, app: any StudyServices) {
        guard let file, state == .idle else { return }
        state = .comparing
        problem = nil
        let version = id
        work = Task {
            do {
                let decoder = try await Recognizer.prepare(entry.pair.from, prefs: app.settings, service: app.service)
                defer { decoder.cancel() }
                var parts = [String]()
                try await MediaAudio.process(file) { piece, _ in
                    if let value = try await decoder.recognize(piece), !value.isEmpty { parts.append(value) }
                }
                try Task.checkCancellation()
                guard !parts.isEmpty else { throw PatterError(l("No speech detected.", "未识别到语音。")) }
                let heard = parts.joined(separator: " ")
                comparison = SpeechComparison(reference: entry.source, heard: heard, language: entry.pair.from)
                stop()
            } catch { if version == id { stop(); problem = error.localizedDescription } }
        }
    }

    func stop() {
        let previous = id
        id = UUID()
        work?.cancel()
        work = nil
        recorder?.stop()
        recorder = nil
        speaker?.stop()
        speaker = nil
        if [.preparing, .recording, .playing].contains(state) {
            AudioRoute.release(previous)
        }
        state = .idle
    }

    func discard() {
        stop()
        file = nil
        problem = nil
        comparison = nil
        seconds = 0
    }
}
