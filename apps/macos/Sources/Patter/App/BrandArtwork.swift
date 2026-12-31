#if os(macOS)
import AppKit
#endif
import SwiftUI

enum PatterIconPalette: String, CaseIterable {
    case jade, blue

    var title: String { self == .jade ? "翡翠绿" : "海蓝" }
    var ink: Color {
        self == .jade ? Color(red: 0.025, green: 0.43, blue: 0.34) : Color(red: 0.055, green: 0.38, blue: 0.77)
    }

    var firstQuote: LinearGradient {
        let colors = self == .jade
            ? [Color(red: 0.41, green: 0.95, blue: 0.72), Color(red: 0.09, green: 0.85, blue: 0.62),
               Color(red: 0, green: 0.66, blue: 0.54)]
            : [Color(red: 0.45, green: 0.92, blue: 1), Color(red: 0.15, green: 0.79, blue: 0.98),
               Color(red: 0, green: 0.59, blue: 0.90)]
        return LinearGradient(colors: colors, startPoint: UnitPoint(x: 0.30, y: 0.28), endPoint: UnitPoint(x: 0.43, y: 0.72))
    }

    var secondQuote: LinearGradient {
        let colors = self == .jade
            ? [Color(red: 0.06, green: 0.78, blue: 0.75), Color(red: 0, green: 0.61, blue: 0.66),
               Color(red: 0, green: 0.46, blue: 0.62)]
            : [Color(red: 0.20, green: 0.69, blue: 1), Color(red: 0.09, green: 0.49, blue: 0.96),
               Color(red: 0.19, green: 0.30, blue: 0.84)]
        return LinearGradient(colors: colors, startPoint: UnitPoint(x: 0.59, y: 0.35), endPoint: UnitPoint(x: 0.77, y: 0.75))
    }
}

/// Two impressions of one closing quote, staggered like successive lines of speech.
struct PatterBrand {
    static let palette = PatterIconPalette.jade
    static let regular = PatterBrand(small: false)
    static let compact = PatterBrand(small: true)

    let first: CGPath
    let second: CGPath

    private init(small: Bool) {
        // Give the small tail a rounder tip so it survives at 16 px and in the menu bar.
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 135, y: 0))
        p.addCurve(to: CGPoint(x: 268, y: 139), control1: CGPoint(x: 215, y: 0), control2: CGPoint(x: 268, y: 58))
        if small {
            p.addCurve(to: CGPoint(x: 53, y: 433), control1: CGPoint(x: 268, y: 271), control2: CGPoint(x: 188, y: 389))
            p.addCurve(to: CGPoint(x: 20, y: 384), control1: CGPoint(x: 19, y: 444), control2: CGPoint(x: -8, y: 405))
        } else {
            p.addCurve(to: CGPoint(x: 46, y: 422), control1: CGPoint(x: 268, y: 260), control2: CGPoint(x: 181, y: 377))
            p.addCurve(to: CGPoint(x: 26, y: 389), control1: CGPoint(x: 24, y: 430), control2: CGPoint(x: 9, y: 406))
        }
        p.addCurve(to: CGPoint(x: 95, y: 281), control1: CGPoint(x: 63, y: 352), control2: CGPoint(x: 84, y: 319))
        p.addCurve(to: CGPoint(x: 87, y: 266), control1: CGPoint(x: 97, y: 273), control2: CGPoint(x: 94, y: 269))
        p.addCurve(to: CGPoint(x: 0, y: 137), control1: CGPoint(x: 33, y: 248), control2: CGPoint(x: 0, y: 200))
        p.addCurve(to: CGPoint(x: 135, y: 0), control1: CGPoint(x: 0, y: 58), control2: CGPoint(x: 56, y: 0))
        p.closeSubpath()

        // The compact pair spans ten pixels at 16 px. Widen the gap from 54 to
        // 104 canvas units so the antialiased edges still read as separate marks.
        var left = CGAffineTransform(translationX: small ? 192 : 217, y: small ? 272 : 288)
        var right = CGAffineTransform(translationX: small ? 564 : 539, y: small ? 352 : 362)
        first = p.copy(using: &left)!
        second = p.copy(using: &right)!
    }

    /// The menu bar and single-color SVGs share the small-size silhouette.
    static let mark: CGPath = {
        let p = CGMutablePath()
        p.addPath(compact.first)
        p.addPath(compact.second)
        return p
    }()

    static func fittedMark(in rect: CGRect) -> CGPath {
        let bounds = mark.boundingBoxOfPath
        let scale = min(rect.width / bounds.width, rect.height / bounds.height)
        var transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                          tx: rect.midX - bounds.midX * scale,
                                          ty: rect.midY - bounds.midY * scale)
        return mark.copy(using: &transform)!
    }
}

struct PatterAppIcon: View {
    var small = false
    var palette = PatterBrand.palette

    var body: some View {
        let quotes = small ? PatterBrand.compact : PatterBrand.regular
        ZStack {
            let tile = RoundedRectangle(cornerRadius: 185.4, style: .continuous)
            let base = Color(red: 0.88, green: 0.94, blue: 0.94)
            tile.fill(LinearGradient(colors: [.white, Color(red: 0.965, green: 0.995, blue: 0.99), base],
                                     startPoint: .top, endPoint: .bottom))
                .overlay {
                    tile.strokeBorder(LinearGradient(colors: [.white, .white.opacity(0.32)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 6)
                }
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(0.16), radius: small ? 10 : 15, y: small ? 5 : 10)
            quote(quotes.first, fill: palette.firstQuote)
            quote(quotes.second, fill: palette.secondQuote)
        }
        .frame(width: 1024, height: 1024)
    }

    private func quote(_ outline: CGPath, fill: LinearGradient) -> some View {
        let path = Path(outline)
        let bounds = outline.boundingBoxOfPath
        let light = UnitPoint(x: (bounds.minX + 48) / 1024, y: bounds.minY / 1024)
        return path.fill(fill)
            .overlay {
                if !small {
                    path.fill(RadialGradient(colors: [.white.opacity(0.18), .clear], center: light, startRadius: 0, endRadius: 155))
                    path.stroke(LinearGradient(colors: [.white.opacity(0.6), .clear, palette.ink.opacity(0.14)],
                                               startPoint: light, endPoint: UnitPoint(x: light.x + 0.1, y: light.y + 0.39)),
                                lineWidth: 7).clipShape(path)
                }
            }
            .frame(width: 1024, height: 1024)
            .shadow(color: palette.ink.opacity(small ? 0 : 0.16), radius: 12, y: 11)
    }
}

#if os(macOS)
/// AppKit tints both quotes. The lower second quote leaves room for the activity dot.
enum StatusGlyph {
    static let size = NSSize(width: 20, height: 18)
    private static let quotes = PatterBrand.fittedMark(in: CGRect(x: 1, y: 2, width: 17, height: 15))

    static func image(active: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(quotes)
            context.fillPath()
            if active { context.fillEllipse(in: CGRect(x: 17, y: 0.5, width: 3, height: 3)) }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Patter"
        return image
    }
}
#endif
