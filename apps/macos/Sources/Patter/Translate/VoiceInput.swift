import CaptureKit
import Foundation
import PatterLanguageKit

/// A single dictation uses the default input and its transcription route. It never
/// joins a caption session or inherits caption language filters or speaker history.
struct VoiceInput {
    struct Settings: Equatable {
        let localReady: Bool
        let configuration: RemoteConfiguration

        var available: Bool {
            if canUse(configuration.stages) { return true }
            return configuration.overrides.contains { $0.key.hasPrefix("input:") && canUse($0.value) }
        }

        private func canUse(_ stages: StageLocations) -> Bool {
            guard let id = stages.asr else { return localReady }
            return configuration.devices.contains { $0.id == id && !$0.asrModel.isEmpty }
        }

        func route(for device: AudioInputDevice) throws -> Route {
            let stages = configuration.overrides["input:\(device.uid)"] ?? configuration.stages
            if let id = stages.asr {
                guard let profile = configuration.devices.first(where: { $0.id == id }), !profile.asrModel.isEmpty else {
                    throw PatterError(l("Check the transcription service in Connections.", "请在「连接」中检查听写服务。"))
                }
                return .remote(profile)
            }
            guard localReady else {
                throw PatterError(l("Choose a transcription model in Models.", "请在「模型」中选择听写模型。"))
            }
            return .local
        }
    }

    enum Route {
        case local
        case remote(RemoteProfile)

        func transcribe(_ samples: [Float], setup: LocalModelSetup? = nil) async throws -> InferenceResult {
            try Task.checkCancellation()
            switch self {
            case .remote(let profile):
                let endpoint = try RemoteEndpoint.shared(profile, token: RemoteCredentials.read(profile.id))
                return try await endpoint.transcribe(samples)
            case .local:
                let setup = setup ?? .selected
                let input = LocalInferenceInput(pcm16Base64: InferencePCM.encode(samples).base64EncodedString(),
                                                streamPartials: false,
                                                cohere: CohereTranscription.isModel(setup.asr) ? .preferences() : nil)
                let result = try await LocalInferencePool.shared.perform(input, owner: nil, setup: setup)
                UsageLedger.shared.record(provider: "", model: setup.asr.lastPathComponent,
                                          audioSeconds: Double(samples.count) / 16_000)
                return result
            }
        }
    }

    static let seconds = 30
    static var noSpeech: PatterError {
        PatterError(l("No speech detected. Try recording again.", "没有听清，请重新录音。"))
    }

    var defaultDevice: () async throws -> AudioInputDevice = {
        guard let device = try AudioInputCatalog.devices().first(where: \.isDefaultInput) else {
            throw PatterError(l("Choose an input device in Sound settings.", "请在系统「声音」设置中选择输入设备。"))
        }
        return device
    }
    var open: (AudioInputDevice, CaptureCancellation) throws -> ProcessAudioInput = {
        try AudioInputDeviceCapture(device: $0, cancellation: $1)
    }
    var recognize: (Route, [Float]) async throws -> InferenceResult = { try await $0.transcribe($1) }

    /// All HAL setup, draining and sample conversion run off the main actor.
    func record(_ device: AudioInputDevice, started: @MainActor () -> Void,
                finished: @MainActor () -> Bool) async throws -> [Float] {
        let cancellation = CaptureCancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let capture = try open(device, cancellation)
            defer { capture.stop() }
            try Task.checkCancellation()
            let deadline = ContinuousClock.now + .seconds(Self.seconds)
            let resampler = InputResampler()
            let limit = Self.seconds * 16_000
            var samples: [Float] = []
            await started()
            while true {
                try Task.checkCancellation()
                while samples.count < limit, let chunk = capture.read(maxFrames: 1024, channel: 0) {
                    try Task.checkCancellation()
                    let (_, pcm) = try resampler.resample(chunk)
                    samples.append(contentsOf: pcm.prefix(limit - samples.count))
                }
                if let failure = capture.failure { throw failure }
                if samples.count >= limit || ContinuousClock.now >= deadline { break }
                if await finished() { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            guard samples.count >= 1_600, samples.contains(where: { abs($0) > 0.0001 }) else {
                throw Self.noSpeech
            }
            return samples
        } onCancel: {
            cancellation.cancel()
        }
    }
}
