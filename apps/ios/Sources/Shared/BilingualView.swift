import SwiftUI

struct BilingualView: View {
    let entry: Entry
    let open: () -> Void
    var body: some View {
        HStack(spacing: 4) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(entry.source).foregroundStyle(.secondary).font(.subheadline)
                    if !entry.result.isEmpty {
                        Text(entry.result).font(.headline)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityHint(l("Open details", "查看详情"))
            ListenButton(value: entry.source, language: entry.pair.from)
                .accessibilityLabel(l("Read original", "朗读原文"))
            if !entry.result.isEmpty { SaveWordButton(entry: entry) }
        }
        .padding(.leading, 17).padding(.trailing, 7).padding(.vertical, 14)
    }
}

struct EntryDetail: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let entry: Entry
    var correction: LineCorrection? = nil
    var open: (() -> Void)?
    @State private var correcting = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.source).font(.title3).textSelection(.enabled)
                            if entry.pair.from == .japanese && app.settings.furigana { JapaneseReading(text: entry.source) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        CopyButton(value: entry.source)
                        ListenButton(value: entry.source, language: entry.pair.from)
                    }.padding(.horizontal, 7)
                    if !entry.result.isEmpty {
                        ResultCard(text: entry.result, language: entry.pair.to, origin: "", busy: false, entry: entry)
                    }
                    if let open {
                        Button(l("Edit in Translate", "在翻译中编辑"), systemImage: "pencil") {
                            dismiss()
                            open()
                        }.glassButtonStyle()
                    }
                }.contentColumn().padding(.vertical, 16)
            }
            .background(WorkspaceBackground())
            .navigationTitle(entry.pair.from.short + " → " + entry.pair.to.short)
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(isPresented: $correcting) {
                if let correction { LineEditor(correction) { dismiss() } }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { CloseButton() }
                if correction != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(l("Edit", "校对")) {
                            app.playback.stop()
                            correcting = true
                        }.accessibilityIdentifier("line.correct")
                    }
                }
            }
        }
        .presentationDetents(correcting ? [.large] : [.medium, .large])
        .onDisappear { app.playback.stop() }
    }
}
