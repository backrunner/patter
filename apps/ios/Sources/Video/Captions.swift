import Foundation

struct Cue: Equatable, Sendable {
    var start: Double
    var end: Double
    var text: String

    func entry(_ pair: LanguagePair) -> Entry {
        Entry(source: text, result: "", pair: pair, start: start, end: end)
    }
}

/// Accept WebVTT, SubRip and the timestamped copy of a video transcript.
/// No network requests, HTML rendering or execution of cue content.
enum CaptionFile {
    private static let timing = try! NSRegularExpression(
        pattern: #"^\[?((?:\d{1,3}:)?\d{1,3}:\d{2}(?:[.,]\d{1,3})?)\]?(?:\s*-->\s*((?:\d{1,3}:)?\d{1,3}:\d{2}(?:[.,]\d{1,3})?)(?:\s+.*)?|\s+(.+))?$"#)
    private static let tags = try! NSRegularExpression(
        pattern: #"(?i)</?(?:[biucv]|ruby|rt|font|lang)(?:[\s.][^<>]*)?>|<\d{1,3}:\d{2}(?::\d{2})?[.,]\d{3}>"#)
    private static let wordTime = try! NSRegularExpression(pattern: #"<\d{1,3}:\d{2}(?::\d{2})?[.,]\d{3}>"#)

    static func parse(_ raw: String) throws -> [Cue] {
        guard raw.utf8.count <= 4_194_304 else { throw CocoaError(.fileReadTooLarge) }
        // A Windows CRLF pair is a single Character. Treat it as one line
        // boundary so counters and multi-line NOTE blocks stay out of cues.
        let lines = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var cues = [Cue]()
        var open: Cue?
        var skipBlock = false

        func finish() {
            guard var item = open else { return }
            open = nil
            // Rolling WebVTT often keeps the last spoken line above a new
            // word-timed line. Keep the new words at their own timestamp.
            // Plain two-line subtitles can be deliberate repetitions.
            if let previous = cues.last, previous.end > previous.start,
               abs(previous.end - item.start) < 0.1,
               let split = item.text.firstIndex(of: "\n") {
                let next = item.text.index(after: split)
                let rest = String(item.text[next...])
                if wordTime.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)) != nil,
                   clean(String(item.text[..<split])) == previous.text {
                    item.text = rest
                }
            }
            item.text = clean(item.text)
            if !item.text.isEmpty { cues.append(item) }
        }

        for (index, line) in lines.enumerated() {
            if line.isEmpty {
                skipBlock = false
                continue
            }
            if skipBlock || line.hasPrefix("WEBVTT") { continue }
            if line == "NOTE" || line.hasPrefix("NOTE ") || line == "REGION" || line == "STYLE" {
                finish()
                skipBlock = true
                continue
            }
            if let match = timing.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) {
                finish()
                func group(_ n: Int) -> String? { Range(match.range(at: n), in: line).map { String(line[$0]) } }
                guard let start = seconds(group(1)) else { continue }
                let end = seconds(group(2))
                if line.contains("-->") && (end ?? -1) <= start { continue }
                open = Cue(start: start, end: end ?? start, text: group(3) ?? "")
            } else if index + 1 < lines.count, lines[index + 1].contains("-->"),
                      Int(line) != nil || index == 0 || lines[index - 1].isEmpty {
                // SubRip counter or optional VTT cue identifier.
                finish()
            } else if line.contains("-->") {
                finish()
            } else if open != nil {
                if open?.text.isEmpty == false { open?.text.append("\n") }
                open?.text.append(line)
            }
        }
        finish()
        guard !cues.isEmpty else {
            throw PatterError(l("Include timestamps such as 0:13, or import SRT or WebVTT subtitles.",
                                "请粘贴带时间戳（如 0:13）的转录稿，或导入 SRT、WebVTT 字幕。"))
        }
        guard cues.count <= 20000 else { throw CocoaError(.fileReadTooLarge) }
        cues.sort { $0.start < $1.start }
        var result: [Cue] = []
        for i in cues.indices {
            var cue = cues[i]
            if cue.end <= cue.start {
                let next = cues.indices.contains(i + 1) ? cues[i + 1].start : cue.start + 4
                cue.end = next > cue.start ? next : cue.start + 0.25
            }
            // Merge duplicated overlays and brief carry-over frames, but
            // retain each complete repetition for sentence-by-sentence practice.
            if let last = result.last, last.text == cue.text,
               cue.start < last.end || (cue.start <= last.end + 0.05 && cue.end - cue.start < 0.1) {
                result[result.count - 1].end = max(last.end, cue.end)
            } else {
                result.append(cue)
            }
        }
        return result
    }

    private static func clean(_ raw: String) -> String {
        tags.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&").trimmed
    }

    private static func seconds(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let parts = raw.replacingOccurrences(of: ",", with: ".").split(separator: ":").compactMap { Double($0) }
        guard parts.count == 2 || parts.count == 3, parts.last! < 60,
              parts.count == 2 || parts[1] < 60 else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    static func index(at second: Double, in entries: [Entry]) -> Int? {
        guard !entries.isEmpty else { return nil }
        var lo = 0, hi = entries.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if (entries[mid].start ?? 0) <= second { lo = mid + 1 }
            else { hi = mid }
        }
        return max(0, lo - 1)
    }
}

struct YouTubeVideo: Equatable, Identifiable {
    let id: String
    let start: Int
    var url: URL { URL(string: "https://www.youtube.com/watch?v=" + id)! }

    /// Resume from a selected line in YouTube. Keep transcription URLs
    /// independent of the playback position.
    func playbackURL(at position: Double?) -> URL {
        let seconds = position.flatMap { $0.isFinite && $0 >= 0 ? Int(min($0, 86400)) : nil } ?? start
        return seconds == 0 ? url : url.appending(queryItems: [URLQueryItem(name: "t", value: "\(seconds)s")])
    }

    init(_ raw: String) throws {
        let invalid = PatterError(l("Enter a YouTube video link.", "请粘贴 YouTube 视频链接。"))
        let value = raw.trimmed
        guard let parts = URLComponents(string: value.contains("://") ? value : "https://" + value),
              let host = parts.host?.lowercased(), parts.scheme == "https" || parts.scheme == "http",
              parts.user == nil, parts.password == nil, parts.port == nil else { throw invalid }
        let path = parts.path.split(separator: "/").map(String.init)
        let items = parts.queryItems ?? []
        let key: String?
        if ["youtu.be", "www.youtu.be"].contains(host) {
            key = path.first
        } else if ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
                   "www.youtube-nocookie.com", "youtube-nocookie.com"].contains(host) {
            if path.first == "watch" { key = items.first(where: { $0.name == "v" })?.value }
            else if path.count == 2, ["embed", "shorts", "live"].contains(path[0]) { key = path[1] }
            else { key = nil }
        } else { key = nil }
        guard let key, key.utf8.count == 11, key.range(of: #"^[a-zA-Z0-9_-]{11}$"#, options: .regularExpression) != nil else { throw invalid }
        id = key
        let t = items.first { $0.name == "t" || $0.name == "start" }?.value ?? ""
        if let seconds = Int(t), (0...86400).contains(seconds) { start = seconds }
        else if !t.isEmpty, t.range(of: #"^(?:\d{1,2}h)?(?:\d{1,3}m)?(?:\d{1,5}s)?$"#, options: .regularExpression) != nil {
            var value = 0, total = 0
            for ch in t {
                if let digit = ch.wholeNumberValue { value = value * 10 + digit }
                else { total += value * (ch == "h" ? 3600 : ch == "m" ? 60 : 1); value = 0 }
            }
            start = min(total, 86400)
        } else { start = 0 }
    }
}
