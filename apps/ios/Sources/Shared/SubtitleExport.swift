import SwiftUI
import UniformTypeIdentifiers

extension TranscriptFormat {
    var contentType: UTType {
        // WebVTT conforms to public.text and has a distinct registered type.
        UTType(filenameExtension: rawValue, conformingTo: .text) ?? .plainText
    }
    func subtitle(_ rows: [Entry]) -> String {
        func nanos(_ seconds: Double?) -> UInt64 {
            guard let seconds, seconds.isFinite, seconds >= 0, seconds < 1e9 else { return 0 }
            return UInt64((seconds * 1000).rounded()) * 1_000_000
        }
        var index = 0
        var result = self == .vtt ? "WEBVTT\n\n" : ""
        for (i, row) in rows.enumerated() {
            let caption = Caption(id: .init(source: 1, epoch: 1, segment: UInt64(i)), sourceID: 1, source: row.pair.from.short,
                                  start: nanos(row.start), end: nanos(row.end),
                                  text: row.source, translation: row.result.isEmpty ? nil : row.result)
            result += TranscriptExport.render(caption, origin: 0, format: self, index: &index)
        }
        return result
    }

    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0, seconds < 1e9 else { return "0:00" }
        let s = Int(seconds)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct SubtitleActions: View {
    @Binding var format: TranscriptFormat?
    var body: some View {
        Menu(l("Export", "导出"), systemImage: "square.and.arrow.up") {
            ForEach(TranscriptFormat.allCases, id: \.rawValue) { type in
                Button(type.rawValue.uppercased()) { format = type }
            }
        }
    }
}

private struct SubtitleExporter: ViewModifier {
    @Environment(AppModel.self) private var app
    @Binding var format: TranscriptFormat?
    let entries: [Entry]
    func body(content: Content) -> some View {
        let type = format ?? .txt
        content.fileExporter(isPresented: Binding(get: { format != nil }, set: { if !$0 { format = nil } }),
                             document: format.map { TextDocument($0.subtitle(entries)) }, contentType: type.contentType,
                             defaultFilename: "Patter." + type.rawValue) { result in
            if case .failure(let error) = result { app.issue = error.localizedDescription }
        }
    }
}

extension View {
    func subtitleExporter(format: Binding<TranscriptFormat?>, entries: [Entry]) -> some View {
        modifier(SubtitleExporter(format: format, entries: entries))
    }
}
