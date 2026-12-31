import AVFoundation
import Speech

/// One backend per session. Resolve permissions and model availability before
/// opening the microphone. A remote ASR engine never receives partial audio
/// unless it is a paired Mac.
@MainActor final class Recognizer {
    let engine: SpeechEngine
    let language: Language
    private let scope = UUID().uuidString
    private var native: SFSpeechRecognizer?
    private var utterance: AppleUtterance?
    private var remote: RemoteEndpoint?
    private var directory: URL?
    private var mt: URL?

    private init(_ engine: SpeechEngine, _ language: Language) {
        self.engine = engine
        self.language = language
    }

    static func prepare(_ language: Language, prefs: Preferences, service: TranslationService,
                        file: Bool = false) async throws -> Recognizer {
        let instance = Recognizer(prefs.speech, language)
        switch prefs.speech {
        case .apple:
            guard let native = SFSpeechRecognizer(locale: Locale(identifier: language.speechID)),
                  native.supportsOnDeviceRecognition else {
                throw PatterError(l("On-device recognition isn’t available for \(language.title). Choose another speech engine.",
                                    "此设备暂不支持\(language.title)的本地听写，请更换语音识别引擎。"))
            }
            let consent = await withCheckedContinuation { reply in
                SFSpeechRecognizer.requestAuthorization { status in reply.resume(returning: status) }
            }
            guard consent == .authorized else {
                throw PatterError(l("Allow Speech Recognition in Settings.", "请在系统设置中允许语音识别。"))
            }
            instance.native = native
        case .mlx, .senseVoice, .whisper:
            guard let model = prefs.speech.modelID else { throw CocoaError(.fileNoSuchFile) }
            instance.directory = try service.models.location(model)
            if prefs.speech == .mlx, prefs.text == .mlx { instance.mt = try? service.models.location(ModelLibrary.mt) }
        case .mac, .custom:
            let remote = try service.speechEndpoint(prefs)
            try await service.consent.require(file ? .media : .audio, at: remote.profile.baseURL)
            instance.remote = remote
        }
        try Task.checkCancellation()
        return instance
    }

    var allowsDrafts: Bool { engine != .custom && (engine == .apple || !ProcessInfo.processInfo.isLowPowerModeEnabled) }

    func recognize(_ piece: SpeechPiece, partial: @escaping @MainActor (String) -> Void = { _ in }) async throws -> String? {
        try Task.checkCancellation()
        if let native {
            if utterance?.id != piece.id {
                utterance?.cancel()
                utterance = AppleUtterance(id: piece.id, recognizer: native, partial: partial)
            }
            guard let active = utterance else { throw CancellationError() }
            try active.append(piece.samples)
            if piece.draft { return nil }
            defer { utterance = nil }
            return try await active.finish()
        }
        if let remote {
            return try await remote.transcribe(piece.samples, sourceID: scope).text?.trimmed
        }
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        return try await LocalModels.transcribe(piece.samples, engine: engine, directory: directory,
                                                language: language, scope: scope, draft: piece.draft, mt: mt).trimmed
    }

    func cancel() { utterance?.cancel(); utterance = nil }
}

/// Apple accepts a stream of buffers. The Rust core sends expanding prefixes.
/// Only append the new tail of each prefix, then await the recognizer's final.
@MainActor private final class AppleUtterance {
    let id: UInt64
    private let request = SFSpeechAudioBufferRecognitionRequest()
    private var task: SFSpeechRecognitionTask?
    private var count = 0
    private var outcome: Result<String, Error>?
    private var reply: CheckedContinuation<String, Error>?
    private var timeout: Task<Void, Never>?

    init(id: UInt64, recognizer: SFSpeechRecognizer, partial: @escaping @MainActor (String) -> Void) {
        self.id = id
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        task = Self.listen(recognizer, request) { [weak self] text, final, error in
            guard let self, self.outcome == nil else { return }
            if let text, final { self.resolve(.success(text)) }
            else if let error {
                if error.domain == "kAFAssistantErrorDomain" && error.code == 1110 { self.resolve(.success("")) }
                else { self.resolve(.failure(error)) }
            } else if let text, !text.isEmpty { partial(text) }
        }
    }

    private nonisolated static func listen(_ recognizer: SFSpeechRecognizer, _ request: SFSpeechAudioBufferRecognitionRequest,
                                           receive: @escaping @MainActor (String?, Bool, NSError?) -> Void) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            let text = result?.bestTranscription.formattedString.trimmed
            let final = result?.isFinal ?? false
            Task { @MainActor in receive(text, final, error as NSError?) }
        }
    }

    func append(_ samples: [Float]) throws {
        guard outcome == nil, samples.count > count else { return }
        let length = AVAudioFrameCount(samples.count - count)
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length),
              let channel = buffer.floatChannelData?[0] else { throw CocoaError(.fileReadUnknown) }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress! + count, count: Int(length)) }
        buffer.frameLength = length
        count = samples.count
        request.append(buffer)
    }

    func finish() async throws -> String {
        request.endAudio()
        if let outcome { return try outcome.get() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                reply = continuation
                timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    self?.task?.cancel()
                    self?.resolve(.failure(PatterError(l("Recognition timed out.", "识别超时。"))))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel() }
        }
    }

    func cancel() {
        task?.cancel()
        resolve(.failure(CancellationError()))
    }

    private func resolve(_ value: Result<String, Error>) {
        guard outcome == nil else { return }
        outcome = value
        timeout?.cancel()
        timeout = nil
        task = nil
        reply?.resume(with: value)
        reply = nil
    }
}
