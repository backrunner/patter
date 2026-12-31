import AVFAudio
import Foundation

/// Audio session changes can block for hundreds of milliseconds. Serialize
/// them away from the main actor. A late stop may only release its own route.
actor AudioRoute {
    enum Use { case microphone, speech, movie }
    static let shared = AudioRoute()
    private var owner: UUID?

    func begin(_ use: Use, for id: UUID) throws {
        try Task.checkCancellation()
        if owner == id { return }
        let session = AVAudioSession.sharedInstance()
        if owner != nil {
            try? session.setActive(false)
            owner = nil
        }
        switch use {
        case .microphone:
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
        case .speech:
            try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        case .movie:
            try session.setCategory(.playback, mode: .moviePlayback)
        }
        try session.setActive(true)
        owner = id
        if Task.isCancelled {
            end(id)
            throw CancellationError()
        }
    }

    private func end(_ id: UUID) {
        guard owner == id else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        owner = nil
    }

    nonisolated static func release(_ id: UUID?) {
        if let id { Task { await shared.end(id) } }
    }
}
