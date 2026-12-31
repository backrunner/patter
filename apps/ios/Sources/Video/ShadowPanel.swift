import SwiftUI

struct ShadowPanel: View {
    @Environment(AppModel.self) private var app
    let entry: Entry
    let hideTranslation: Bool
    let recording: ShadowRecording
    let stopSource: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(entry.source).font(.title2.weight(.medium)).textSelection(.enabled)
                    if entry.pair.from == .japanese && app.settings.furigana { JapaneseReading(text: entry.source) }
                    if !hideTranslation && !entry.result.isEmpty {
                        Text(entry.result).font(.body).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(19).paper()
                HStack(spacing: 12) {
                    if recording.state == .idle {
                        Button {
                            stopSource()
                            recording.record()
                        } label: {
                            Label(recording.file == nil ? l("Record", "录音") : l("Again", "重录"), systemImage: "mic.fill")
                                .frame(minHeight: 30)
                        }.jadeButtonStyle().accessibilityIdentifier("shadow.record")
                        if recording.file != nil {
                            Button(l("Listen", "回听"), systemImage: "play.fill") {
                                stopSource()
                                recording.listen()
                            }.glassButtonStyle()
                            Button(l("Compare", "对照"), systemImage: "text.bubble") {
                                stopSource()
                                recording.compare(entry, app: app)
                            }.glassButtonStyle()
                        }
                    } else {
                        if recording.state == .recording {
                            Image(systemName: "record.circle.fill").foregroundStyle(.red)
                            Text(TranscriptFormat.time(recording.seconds)).monospacedDigit()
                        } else { ProgressView().controlSize(.small) }
                        Button(l("Stop", "停止"), systemImage: "stop.fill") { recording.stop() }
                            .jadeButtonStyle()
                    }
                }
                .font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity)
                if let failure = recording.problem { InlineFailure(message: failure) }
                if let comparison = recording.comparison {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(l("What Patter heard", "识别到的跟读")).font(.caption).foregroundStyle(.secondary)
                        Text(comparison.heard)
                        if !comparison.skipped.isEmpty {
                            Text(l("Listen again", "再听一遍") + " · " + comparison.skipped.joined(separator: "  "))
                                .font(.subheadline.weight(.medium)).foregroundStyle(Color.jadeText)
                        }
                    }.padding(17).frame(maxWidth: .infinity, alignment: .leading).paper()
                } else {
                    Text(l("Your take is cleared when you change lines. Compare uses your selected speech engine.",
                           "切换句子会清除录音。「对照」会使用已选的语音识别引擎。"))
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: .infinity)
                }
            }.contentColumn().padding(.vertical, 5)
        }
    }
}
