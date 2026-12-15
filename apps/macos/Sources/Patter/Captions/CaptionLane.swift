import AppKit
import SwiftUI

/// The window and the appearance settings determine the slots. Neither the
/// current draft's length nor a late translation can resize another source.
struct CaptionMetrics {
    static let inset: CGFloat = 3
    static let headerHeight: CGFloat = 14
    static let secondaryScale: CGFloat = 0.8

    let lines: Int
    let spacing: CGFloat
    let showsHeader: Bool
    let height: CGFloat
    let gap: CGFloat
    let needsScrolling: Bool
    let sideBySide: Bool
    let horizontalInset: CGFloat
    let columnWidth: CGFloat
    let separated: Bool

    static func textHeight(_ size: CGFloat, typeface: SubtitleTypeface) -> CGFloat {
        let font = typeface == .monospaced ? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                                          : NSFont.systemFont(ofSize: size)
        return ceil(font.ascender - font.descender + font.leading)
    }

    init(panelHeight: CGFloat, panelWidth: CGFloat = 420, sources: [String] = [], style: CaptionStyle) {
        let main = Self.textHeight(style.size, typeface: style.typeface)
        let secondary = Self.textHeight(style.size * Self.secondaryScale, typeface: style.typeface)
        let space = panelHeight - Self.inset * 2
        horizontalInset = min(20, max(12, floor(panelWidth / 32)))
        // Divide a wide window only when each half can hold a line of speech
        // and its own source name. Drafts and speaker changes never flip axes.
        let column = panelWidth / 2 - horizontalInset * 2
        let pair = main + (style.layout == .bilingual ? secondary + 1 : main)
        let headerHeight = style.labels ? Self.headerHeight : 0
        let roomForTwoPairs = space >= 2 * pair + 18
        sideBySide = sources.count == 2 && column >= max(265, style.size * 13)
            && space >= pair + headerHeight + 4 && style.lines > 2 && !(style.lines >= 4 && roomForTwoPairs)
        let rows = sideBySide ? 1 : max(1, sources.count)
        let count = CGFloat(rows)
        let extra = space - main * count
        let targetGap: CGFloat = rows == 2 && roomForTwoPairs ? 14 : 5
        gap = extra >= 0 ? min(targetGap, floor(extra / max(1, count - 1))) : 5
        separated = rows > 1 && gap >= 10
        let available = floor((space - (count - 1) * gap) / count)
        needsScrolling = extra < 0
        let limit = max(1, min(4, style.lines) / rows)
        func context(_ n: Int) -> CGFloat {
            (style.layout == .bilingual && n >= 2) || (style.showPrevious && n >= 3) ? secondary : 0
        }
        func textBlock(_ n: Int) -> CGFloat {
            context(n) > 0 ? secondary + main * CGFloat(n - 1) : main * CGFloat(n)
        }
        let headerSpace: CGFloat = sideBySide && style.labels ? Self.headerHeight + 1 : 0
        let budget = (1...limit).last { textBlock($0) + (context($0) > 0 ? 1 : 0) + headerSpace <= available } ?? 1
        let gaps: CGFloat = context(budget) > 0 ? 1 : 0
        let remaining = available - textBlock(budget)
        // A short panel can still show both languages by keeping the name alongside.
        let stackedPair = rows == 2 && budget >= 2 && panelWidth >= 560
        let header = style.labels && !stackedPair && remaining >= Self.headerHeight + 1 + gaps
        let free = remaining - (header ? Self.headerHeight : 0)
        let intervals = gaps + (header ? 1 : 0)
        lines = budget
        spacing = max(1, min(4, floor(free / max(1, intervals))))
        showsHeader = header
        height = textBlock(budget) + intervals * spacing + (header ? Self.headerHeight : 0)
        // All compact lanes share one column. Short names give space back to the text.
        if style.labels && !header {
            let font = NSFont.systemFont(ofSize: 11, weight: .medium)
            let widest = sources.map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
            let contentWidth = panelWidth - 2 * horizontalInset
            let canWrap = height >= 3 * Self.headerHeight + 3
            let preferred = canWrap ? max(150, floor(contentWidth * 0.22)) : 252
            columnWidth = min(floor(contentWidth * 0.4), preferred, max(76, ceil(widest) + 4))
        } else {
            columnWidth = 0
        }
    }
}

struct CaptionLane: View {
    struct Line {
        let text: String
        let translation: String?
        var speaker: SpeakerTurn? = nil
        var previous: String? = nil
        var translationPending = false
        var placeholder = false
    }

    let source: String
    let lines: [Line]
    let metrics: CaptionMetrics
    let singleLine: Bool
    private var style = CaptionStyle()
    private var ink: Color { style.light ? .black : .white }
    private var alignment: Alignment { style.centered ? .center : .leading }

    init(source: String, lines: [Line], metrics: CaptionMetrics, singleLine: Bool = false) {
        self.source = source
        self.lines = lines
        self.metrics = metrics
        self.singleLine = singleLine
    }

    var body: some View {
        GeometryReader { proxy in
            // Keep the outer lane fixed, but center only the visible lines.
            // Empty translation and history slots must not push the text up.
            VStack(spacing: metrics.spacing) {
                if metrics.showsHeader {
                    label(speaker: lines.count == 1 ? lines.first?.speaker : nil, compact: proxy.size.width < 340)
                        .frame(maxWidth: .infinity, alignment: alignment)
                        .frame(height: CaptionMetrics.headerHeight)
                }
                ForEach(lines.indices, id: \.self) { index in
                    let line = lines[index]
                    HStack(spacing: floor(metrics.horizontalInset * 0.75)) {
                        if !metrics.showsHeader && style.labels {
                            sourceColumn(line.speaker)
                                .frame(width: metrics.columnWidth, alignment: .leading)
                        } else if !style.labels || lines.count > 1, let speaker = line.speaker {
                            speakerName(speaker, compact: proxy.size.width < 340)
                                .frame(width: proxy.size.width < 340 ? 32 : 65, alignment: .leading)
                        }
                        subtitle(line)
                    }
                }
            }
            .frame(width: proxy.size.width, height: metrics.height)
        }
        .frame(height: metrics.height)
        .accessibilityElement(children: .combine)
    }

    private var turnHeight: CGFloat {
        let header = metrics.showsHeader ? CaptionMetrics.headerHeight + metrics.spacing : 0
        return lines.count > 1 ? floor((metrics.height - header - metrics.spacing) / 2) : metrics.height - header
    }

    @ViewBuilder
    private func sourceColumn(_ speaker: SpeakerTurn?) -> some View {
        if let speaker, turnHeight >= 3 * CaptionMetrics.headerHeight + 3 {
            VStack(alignment: .leading, spacing: 3) {
                label(speaker: nil, inline: true)
                speakerName(speaker)
            }
        } else {
            label(speaker: speaker, inline: true)
        }
    }

    private func speakerName(_ speaker: SpeakerTurn, compact: Bool = false) -> some View {
        Group {
            if compact {
                HStack(spacing: 2) {
                    Image(systemName: speaker.speakers.count > 1 ? "person.2.fill" : "person.fill")
                    Text(verbatim: speaker.speakers.isEmpty ? "?" : speaker.speakers.map(String.init).joined(separator: "+"))
                }
            } else {
                Text(verbatim: speaker.label)
            }
        }
        .font(.system(size: 11, weight: .medium)).foregroundStyle(ink.opacity(0.7))
        .lineLimit(1).truncationMode(.middle).help(speaker.label)
        .accessibilityElement(children: .ignore).accessibilityLabel(speaker.label)
    }

    private func label(speaker: SpeakerTurn?, inline: Bool = false, compact: Bool = false) -> some View {
        HStack(spacing: inline ? 4 : 8) {
            Text(verbatim: source)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ink.opacity(0.65))
                .lineLimit(inline && turnHeight >= 2 * CaptionMetrics.headerHeight ? 2 : 1)
                .truncationMode(.middle)
                .help(Text(verbatim: source))
            if let speaker {
                if !inline {
                    Rectangle().fill(ink.opacity(0.25)).frame(width: 1, height: 10).accessibilityHidden(true)
                }
                speakerName(speaker, compact: inline || compact).layoutPriority(1)
            }
        }
    }

    private func subtitle(_ line: Line) -> some View {
        let budget = max(1, metrics.lines / lines.count)
        let translation = line.translation.flatMap { $0.isEmpty || $0 == line.text ? nil : $0 }
        let bilingual = style.layout == .bilingual && budget >= 2
            && (translation == nil ? line.translationPending : !singleLine)
        let previous = !bilingual && style.showPrevious && budget >= 3 ? line.previous : nil
        let context = bilingual ? line.text : previous
        let waiting = bilingual && translation == nil
        let mainLines = singleLine ? 1 : max(1, budget - (context == nil ? 0 : 1))
        return VStack(spacing: metrics.spacing) {
            if line.placeholder {
                Text(verbatim: line.text)
                    .font(.system(size: style.size * CaptionMetrics.secondaryScale, design: style.typeface.design))
                    .foregroundStyle(ink.opacity(0.76))
                    .lineLimit(1).frame(maxWidth: .infinity, alignment: alignment)
            } else if let context {
                Text(verbatim: context)
                    .font(.system(size: style.size * CaptionMetrics.secondaryScale, design: style.typeface.design))
                    .foregroundStyle(ink.opacity(bilingual ? 0.9 : 0.65))
                    .lineLimit(waiting && !singleLine ? budget : 1)
                    .frame(maxWidth: .infinity, alignment: alignment)
            }
            if !waiting && !line.placeholder {
                Text(verbatim: style.layout == .original ? line.text : (translation ?? line.text))
                    .font(.system(size: style.size, weight: .medium, design: style.typeface.design))
                    .foregroundStyle(ink)
                    .lineLimit(mainLines)
                    .frame(maxWidth: .infinity, alignment: alignment)
                    .layoutPriority(1)
            }
        }
        .multilineTextAlignment(style.centered ? .center : .leading)
        .shadow(color: style.shadow ? (style.light ? .white : .black) : .clear, radius: 1.2)
    }
}

/// The preview and the panel share one flat, translucent surface.
struct CaptionSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.displayScale) private var scale
    private var style = CaptionStyle()

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let background = Color(white: style.light ? 0.99 : 0.055)
        content
            .clipShape(shape)
            .background(background.opacity(solid ? 1 : style.opacity), in: shape)
            .overlay(shape.strokeBorder((style.light ? Color.black : .white).opacity(0.12), lineWidth: 1 / scale)
                .allowsHitTesting(false))
    }
}
