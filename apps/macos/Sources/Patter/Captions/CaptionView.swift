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
    @Environment(\.displayScale) private var scale
    private var style = CaptionStyle()

    init(state: AppState) {
        self.state = state
    }

    var body: some View {
        let allIDs = state.captionLanes
        let ids: [UInt64] = if let focused = state.focused {
            [focused]
        } else if style.maxSources > 0 {
            Array(allIDs.prefix(style.maxSources))
        } else {
            allIDs
        }
        // Idle sources and partials without a language must not toggle the other
        // sources between single-line and bilingual on every decoding pass.
        let languages = ids.compactMap { id -> Set<String>? in
            guard let line = state.latest[id] else { return nil }
            if line.languages.isEmpty && line.translationPending && line.translation == nil { return nil }
            return Set(line.languages.map { $0.lowercased() })
        }
        let sameLanguage = languages.first?.count == 1 && languages.allSatisfy { $0 == languages.first }
        let singleLine = ids.count > 1 && !languages.isEmpty && !sameLanguage
        GeometryReader { geometry in
            let metrics = CaptionMetrics(panelHeight: geometry.size.height, panelWidth: geometry.size.width,
                                         sources: ids.map { state.active[$0] ?? "" }, style: style)
            let layout = metrics.sideBySide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: metrics.gap))
            let rows = layout {
                ForEach(ids, id: \.self) { id in
                    CaptionLane(source: state.active[id] ?? "",
                                lines: lines(for: id, budget: singleLine ? 1 : metrics.lines, multiple: ids.count > 1),
                                metrics: metrics, singleLine: singleLine)
                        .padding(.horizontal, metrics.horizontalInset)
                }
            }
            .padding(.vertical, CaptionMetrics.inset)
            .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            .overlay {
                let rule = Rectangle().fill((style.light ? Color.black : .white).opacity(0.17))
                    .accessibilityHidden(true).allowsHitTesting(false)
                if metrics.sideBySide {
                    rule.frame(width: 1 / scale).padding(.vertical, 14)
                } else if metrics.separated {
                    rule.frame(height: 1 / scale).padding(.horizontal, metrics.horizontalInset)
                }
            }
            if metrics.needsScrolling {
                ScrollView(.vertical, showsIndicators: false) { rows }
            } else {
                rows
            }
        }
        .transaction { $0.animation = nil }
        .modifier(CaptionSurface())
        .contextMenu {
            Button(allIDs.count > 2 ? l("Show all sources", "多路同看") : l("Show two sources", "双路同看")) { state.focused = nil }
            ForEach(allIDs, id: \.self) { id in
                Button(state.active[id] ?? "") { state.focused = id }
            }
            Divider()
            Picker(l("Display", "显示内容"), selection: style.$layout) {
                ForEach(CaptionLayout.allCases) { Text($0.title).tag($0) }
            }
            Button(l("Stop captions", "停止字幕")) { state.stopAll() }
            ForEach(state.automaticApplications, id: \.bundleID) { app in
                Button(l("Never start for \(app.name)", "不再为“\(app.name)”自动开始")) { state.setAutomaticRule(.never, for: app.bundleID) }
            }
        }
    }

    private func lines(for id: UInt64, budget: Int, multiple: Bool) -> [CaptionLane.Line] {
        guard let line = state.latest[id] else {
            return [.init(text: l("Waiting for speech…", "等待语音…"), translation: nil, placeholder: true)]
        }
        let turns = line.speakerTurns.filter { !$0.text.isEmpty }.suffix(!multiple && budget >= 2 ? 2 : 1)
        if !turns.isEmpty {
            return turns.map { .init(text: $0.text, translation: line.retainedTranslation ?? $0.translation, speaker: $0,
                                     translationPending: line.translationPending) }
        }
        let hasTranslation = line.translation.map { !$0.isEmpty && $0 != line.text } ?? false
        let usesOriginal = style.layout == .bilingual && (line.translationPending || hasTranslation)
        let previous = !usesOriginal && style.showPrevious && budget >= 3 ? state.captions.last(where: {
            $0.id.source == id && $0.id.epoch == line.id.epoch && $0.id.segment < line.id.segment
        }) : nil
        return [.init(text: line.text, translation: line.retainedTranslation ?? line.translation,
                      previous: previous.map { style.layout == .original ? $0.text : ($0.translation ?? $0.text) },
                      translationPending: line.translationPending)]
    }
}
