import SwiftUI

/// A snapshot of one OCR box or timed cue. Apply only if the source is still current.
struct LineCorrection: Identifiable {
    let entry: Entry
    var separatePrice = false
    let update: @MainActor (String, String) -> Bool
    var id: UUID { entry.id }

    func canApply(_ source: String, _ result: String) -> Bool {
        let source = source.trimmed, result = result.trimmed
        return !source.isEmpty && (entry.result.isEmpty || !result.isEmpty)
            && source.utf8.count <= 65_536 && result.utf8.count <= 65_536
            && (source != entry.source || result != entry.result)
    }

    @MainActor func apply(_ source: String, _ result: String) -> Bool {
        canApply(source, result) && update(source.trimmed, result.trimmed)
    }
}

struct LineEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    let correction: LineCorrection
    let done: () -> Void
    @State private var source: String
    @State private var result: String
    @State private var issue: String?
    @State private var job: Task<Void, Never>?

    init(_ correction: LineCorrection, done: @escaping () -> Void) {
        self.correction = correction
        self.done = done
        _source = State(initialValue: correction.entry.source)
        _result = State(initialValue: correction.entry.result)
    }

    var body: some View {
        let entry = correction.entry
        Form {
            Section {
                TextField(l("Original", "原文"), text: $source, axis: .vertical)
                    .lineLimit(2...8).disabled(job != nil).accessibilityIdentifier("correct.source")
            } header: { Text(entry.pair.from.title) }
            Section {
                TextField(l("Translation", "译文"), text: $result, axis: .vertical)
                    .lineLimit(2...8).disabled(job != nil).accessibilityIdentifier("correct.result")
                if job != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Spacer()
                        Button(l("Stop", "停止")) { cancel() }
                    }
                } else {
                    Button(l("Translate this line", "重新翻译本句"), systemImage: "translate") { translate() }
                        .disabled(source.trimmed.isEmpty).accessibilityIdentifier("correct.translate")
                }
            } header: { Text(entry.pair.to.title) } footer: {
                if entry.start != nil {
                    Text(l("Timing stays the same. Save the practice to keep your edits.",
                           "时间轴保持不变。保存练习后，下次打开仍可看到修改。"))
                } else if correction.separatePrice {
                    Text(l("The price is a separate label. Tap it in Overlay to edit it.",
                           "同行价格会保留。如需改价，请在原图对照中单独点按价格。"))
                } else {
                    Text(l("Changes apply to this page and the image you share.", "修改会更新当前页和分享的译文图片。"))
                }
            }
            if let issue { Text(issue).font(.footnote).foregroundStyle(.red) }
        }
        .navigationTitle(entry.start == nil ? l("Correct text", "校对文字") : l("Edit subtitle", "校对字幕"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(l("Apply", "应用")) {
                    if correction.apply(source, result) { done() }
                    else { issue = l("The line has changed. Open it again.", "内容已更新，请重新打开。") }
                }.disabled(job != nil || !correction.canApply(source, result))
                    .accessibilityIdentifier("correct.apply")
            }
        }
        .onDisappear { cancel() }
        .onChange(of: phase) { _, phase in if phase == .background { cancel() } }
        .onChange(of: app.settings) { _, _ in cancel() }
    }

    private func cancel() {
        job?.cancel()
        job = nil
    }

    private func translate() {
        issue = nil
        let text = source.trimmed
        job = Task {
            defer { if !Task.isCancelled { job = nil } }
            do {
                let value = try await app.service.perform(text, pair: correction.entry.pair, using: app.settings)
                try Task.checkCancellation()
                result = value
            } catch is CancellationError {
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}
