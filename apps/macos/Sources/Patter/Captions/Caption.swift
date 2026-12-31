import PatterLanguageKit

struct Caption: Identifiable {
    struct ID: Hashable {
        let source, epoch, segment: UInt64
    }
    let id: ID
    let sourceID: UInt64
    let source: String
    let start: UInt64
    let end: UInt64
    let text: String
    let translation: String?
    var speakerTurns: [SpeakerTurn] = []
    var languages: [String] = []
    var words: [TimedWord]?
    var timelineOrigin: UInt64? = nil
    var translationPending = false
    // Only populated on the live view's copy. Never archive a draft as a translation.
    var retainedTranslation: String? = nil
}

extension SpeakerTurn {
    var label: String {
        if speakers.isEmpty { return l("Unknown speaker", "说话人待定") }
        let numbers = speakers.map(String.init).joined(separator: " + ")
        return (speakers.count > 1 ? l("Overlap ", "同时发言 ") : l("Speaker ", "说话人 ")) + numbers
    }
}
