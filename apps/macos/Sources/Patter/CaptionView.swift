import SwiftUI

extension SpeakerTurn {
    var label: String {
        if speakers.isEmpty { return l("Unknown speaker", "说话人待定") }
        let numbers = speakers.map(String.init).joined(separator: " + ")
        return (speakers.count > 1 ? l("Overlap ", "同时发言 ") : l("Speaker ", "说话人 ")) + numbers
    }
}

struct CaptionView: View {
    @ObservedObject var state: AppState
    @Environment(\.accessibilityReduceTransparency) private var solid
    private var style = CaptionStyle()

    var body: some View {
        let ids = state.focused.map { [$0] } ?? Array(state.active.keys.sorted().prefix(2))
        let languages = ids.map { id in Set((state.latest[id]?.languages ?? []).map { $0.lowercased() }) }
        let sameLanguage = languages.first?.count == 1 && languages.allSatisfy { $0 == languages.first }
        GeometryReader { geometry in
            let available = max(1, Int((geometry.size.height - 16) / max(14, style.size * 1.12)))
            let budget = max(1, min(style.lines, available) / max(1, ids.count))
            VStack(alignment: .leading, spacing: 5) {
                ForEach(ids, id: \.self) { id in
                    if let line = state.latest[id] {
                        let turns = line.speakerTurns.filter { !$0.text.isEmpty }.suffix(ids.count == 1 && budget >= 2 ? 2 : 1)
                        if turns.isEmpty {
                            let previous = style.showPrevious && budget >= 3 ? state.captions.last(where: {
                                $0.id.source == id && $0.id.epoch == line.id.epoch && $0.id.segment < line.id.segment
                            }) : nil
                            captionRow(source: line.source, speaker: nil, original: line.text, translation: line.translation,
                                       budget: ids.count > 1 && !sameLanguage ? 1 : budget,
                                       previous: previous.map { style.layout == .original ? $0.text : ($0.translation ?? $0.text) })
                        } else {
                            let perTurn = max(1, budget / turns.count)
                            ForEach(Array(turns.enumerated()), id: \.offset) { index, turn in
                                captionRow(source: index == 0 ? line.source : nil, speaker: turn.label,
                                           original: turn.text, translation: turn.translation,
                                           budget: ids.count > 1 && !sameLanguage ? 1 : perTurn)
                            }
                        }
                    } else {
                        captionRow(source: state.active[id], speaker: nil, original: l("Waiting for speech…", "等待语音…"),
                                   translation: nil, budget: 1)
                    }
                }
            }.padding(.horizontal, 16).padding(.vertical, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
        .background((style.light ? Color.white : .black).opacity(solid ? 1 : style.opacity), in: RoundedRectangle(cornerRadius: 14))
        .contextMenu {
            Button(l("Show two sources", "双路同看")) { state.focused = nil }
            ForEach(state.active.keys.sorted(), id: \.self) { id in
                Button(state.active[id] ?? "") { state.focused = id }
            }
            Divider()
            Picker(l("Display", "显示内容"), selection: style.$layout) {
                ForEach(CaptionLayout.allCases) { Text($0.title).tag($0) }
            }
            Button(l("Stop captions", "停止字幕")) { state.stopAll() }
        }
    }

    private func captionRow(source: String?, speaker: String?, original: String, translation: String?,
                            budget: Int, previous: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            if style.labels || speaker != nil {
                VStack(alignment: .leading, spacing: 1) {
                    if style.labels, let source { Text(source) }
                    if let speaker { Text(speaker) }
                }.font(.caption.weight(.medium)).foregroundStyle((style.light ? Color.black : .white).opacity(0.78))
                    .lineLimit(1).frame(width: 86, alignment: .leading)
            }
            SubtitleText(text: original, translation: translation, budget: budget, previous: previous)
        }.accessibilityElement(children: .combine)
    }
}
