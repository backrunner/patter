#if os(macOS)
import AppKit
#else
import Foundation
#endif
import UniformTypeIdentifiers
import PatterLanguageKit

enum TranscriptFormat: String, CaseIterable { case txt, srt, vtt }

extension Caption {
    func matchesTranscript(_ search: String) -> Bool {
        search.isEmpty || text.localizedCaseInsensitiveContains(search) || translation?.localizedCaseInsensitiveContains(search) == true
            || speakerTurns.contains { $0.text.localizedCaseInsensitiveContains(search) || $0.translation?.localizedCaseInsensitiveContains(search) == true }
    }
}

enum TranscriptExport {
    private static func timestamp(_ milliseconds: UInt64, comma: Bool = false) -> String {
        let seconds = milliseconds / 1000
        return String(format: "%02llu:%02llu:%02llu%@%03llu", seconds / 3600, seconds / 60 % 60, seconds % 60,
                      comma ? "," : ".", milliseconds % 1000)
    }

    private static func payload(_ original: String, _ translation: String?, _ label: String? = nil) -> String {
        let original = [label, original].compactMap { $0 }.joined(separator: " · ")
        return [original, translation].compactMap { $0 }
            .flatMap { $0.split(whereSeparator: \.isNewline).map(String.init) }.joined(separator: "\n")
    }
    private static func escaped(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
    // WebVTT timestamps must increase strictly inside the cue. Preserve punctuation and
    // whitespace verbatim and fall back to the ordinary cue after any display conversion.
    private static func timedPayload(_ row: Caption, text: String, start: UInt64, end: UInt64) -> String? {
        guard let words = row.words, !words.isEmpty else { return nil }
        let original = payload(row.text, nil)
        var cursor = original.startIndex
        var previous = start
        var result = ""
        for word in words {
            guard !word.word.isEmpty, word.start.isFinite, word.start >= 0,
                  word.start < Double(end - start) / 1000,
                  let range = original.range(of: word.word, range: cursor..<original.endIndex)
            else { return nil }
            result += escaped(String(original[cursor..<range.lowerBound]))
            let time = start + UInt64((word.start * 1000).rounded())
            if time > previous && time < end {
                result += "<\(timestamp(time))>"
                previous = time
            }
            result += escaped(String(original[range]))
            cursor = range.upperBound
        }
        return result + escaped(String(original[cursor...])) + escaped(String(text.dropFirst(original.count)))
    }

    static func render(_ row: Caption, origin: UInt64, format: TranscriptFormat, index: inout Int) -> String {
        let start = (row.start - min(origin, row.start)) / 1_000_000
        let end = max(start + 1, (row.end - min(origin, row.end)) / 1_000_000)
        let turns = row.speakerTurns.sorted { $0.start < $1.start }
        let original = payload(row.text, row.translation == row.text ? nil : row.translation)
        let speakerText = turns.map { payload($0.text, $0.translation == $0.text ? nil : $0.translation, $0.label) }
        if format == .txt {
            return "[\(timestamp(start).prefix(while: { $0 != "." }))] \(row.source)\n"
                + (turns.isEmpty ? original : speakerText.joined(separator: "\n")) + "\n\n"
        }
        func cue(_ text: String, _ begin: UInt64, _ finish: UInt64) -> String {
            index += 1
            let comma = format == .srt
            let timed = format == .vtt && turns.isEmpty ? timedPayload(row, text: text, start: begin, end: finish) : nil
            return "\(index)\n\(timestamp(begin, comma: comma)) --> \(timestamp(finish, comma: comma))\n\(timed ?? escaped(text))\n\n"
        }
        guard !turns.isEmpty else { return cue(original, start, end) }
        let duration = Double(end - start) / 1000
        func offset(_ seconds: Double) -> UInt64 {
            guard seconds.isFinite else { return 0 }
            return UInt64(min(duration, max(0, seconds)) * 1000)
        }
        return zip(turns, speakerText).map { turn, text in
            let from = min(end - 1, start + offset(turn.start))
            return cue(text, from, max(from + 1, min(end, start + offset(turn.end))))
        }.joined()
    }

    /// Split input is grouped by source and ordered by time within each source.
    /// Temporary files live on the destination volume, so a failed export leaves
    /// any existing file untouched and never exposes a partial track directory.
    static func write(to url: URL, format: TranscriptFormat, split: Bool, origin: UInt64,
                      enumerate: ((_ append: (Caption) throws -> Void) throws -> Void)) throws {
        let fm = FileManager.default
        let stage = url.deletingLastPathComponent().appending(path: ".patter-export-" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        if split { try fm.createDirectory(at: stage, withIntermediateDirectories: false) }
        var handle: FileHandle?
        defer { try? handle?.close() }
        var current: UInt64?, index = 0
        try enumerate { row in
            if handle == nil || (split && current != row.sourceID) {
                try handle?.close()
                let safeName = row.source.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
                    .joined(separator: "-")
                var stem = ""
                var utf8Count = 0
                for ch in safeName {
                    let chBytes = ch.utf8.count
                    if utf8Count + chBytes > 96 { break }
                    stem.append(ch)
                    utf8Count += chBytes
                }
                if stem.isEmpty { stem = "Track" }
                let file = split ? stage.appending(path: "\(row.sourceID)-\(stem).\(format.rawValue)") : stage
                try Data((format == .vtt ? "WEBVTT\n\n" : "").utf8).write(to: file, options: .withoutOverwriting)
                handle = try FileHandle(forWritingTo: file)
                try handle?.seekToEnd()
                index = 0; current = row.sourceID
            }
            try handle?.write(contentsOf: Data(render(row, origin: origin, format: format, index: &index).utf8))
        }
        guard handle != nil else { throw PatterError(l("No matching captions to export.", "没有可以导出的匹配字幕。")) }
        try handle?.close(); handle = nil
        if !split, fm.fileExists(atPath: url.path) { _ = try fm.replaceItemAt(url, withItemAt: stage) }
        else { try fm.moveItem(at: stage, to: url) }
    }

    #if os(macOS)
    @MainActor static func destination(format: TranscriptFormat, split: Bool) -> URL? {
        if split {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.canCreateDirectories = true
            panel.message = l("Choose where to create a folder containing one subtitle file per source.",
                              "选择保存位置，Patter 将新建文件夹，并为每个来源写入一份字幕。")
            guard panel.runModal() == .OK, let folder = panel.url else { return nil }
            let stem = "Patter-" + format.rawValue.uppercased()
            var counter = 1, url = folder.appending(path: stem)
            while FileManager.default.fileExists(atPath: url.path) { counter += 1; url = folder.appending(path: "\(stem)-\(counter)") }
            return url
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue, conformingTo: .plainText) ?? .plainText]
        panel.nameFieldStringValue = "Patter." + format.rawValue
        return panel.runModal() == .OK ? panel.url : nil
    }
    #endif
}
