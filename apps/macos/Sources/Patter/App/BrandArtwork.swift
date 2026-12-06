import AppKit
import SwiftUI

enum PatterIconPalette: String, CaseIterable {
    case jade, blue

    var title: String { self == .jade ? "翡翠绿" : "海蓝" }
    var top: Color {
        self == .jade ? Color(red: 0.12, green: 0.74, blue: 0.54) : Color(red: 0.16, green: 0.64, blue: 0.96)
    }
    var bottom: Color {
        self == .jade ? Color(red: 0.015, green: 0.39, blue: 0.31) : Color(red: 0.055, green: 0.32, blue: 0.73)
    }
    var ink: Color {
        self == .jade ? Color(red: 0.025, green: 0.43, blue: 0.34) : Color(red: 0.055, green: 0.38, blue: 0.77)
    }
    var tint: Color {
        self == .jade ? Color(red: 0.63, green: 0.92, blue: 0.78) : Color(red: 0.64, green: 0.85, blue: 1)
    }
}

/// Speech becomes text: a voice bubble sits above a translated caption bubble.
/// Color artwork, standalone logo and menu bar all use these same vector paths.
enum PatterBrand {
    static let palette = PatterIconPalette.jade

    /// Top-left coordinates in the 1024-point app icon canvas.
    static let voiceBubble: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 348, y: 244))
        p.addLine(to: CGPoint(x: 624, y: 244))
        p.addCurve(to: CGPoint(x: 744, y: 364), control1: CGPoint(x: 697, y: 244), control2: CGPoint(x: 744, y: 291))
        p.addLine(to: CGPoint(x: 744, y: 452))
        p.addCurve(to: CGPoint(x: 624, y: 572), control1: CGPoint(x: 744, y: 525), control2: CGPoint(x: 697, y: 572))
        p.addLine(to: CGPoint(x: 402, y: 572))
        p.addCurve(to: CGPoint(x: 282, y: 646), control1: CGPoint(x: 358, y: 610), control2: CGPoint(x: 308, y: 646))
        p.addCurve(to: CGPoint(x: 272, y: 622), control1: CGPoint(x: 266, y: 646), control2: CGPoint(x: 263, y: 635))
        p.addCurve(to: CGPoint(x: 292, y: 560), control1: CGPoint(x: 286, y: 599), control2: CGPoint(x: 292, y: 579))
        p.addCurve(to: CGPoint(x: 228, y: 452), control1: CGPoint(x: 251, y: 542), control2: CGPoint(x: 228, y: 502))
        p.addLine(to: CGPoint(x: 228, y: 364))
        p.addCurve(to: CGPoint(x: 348, y: 244), control1: CGPoint(x: 228, y: 291), control2: CGPoint(x: 275, y: 244))
        p.closeSubpath()
        return p
    }()

    static let captionBubble: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 466, y: 430))
        p.addLine(to: CGPoint(x: 678, y: 430))
        p.addCurve(to: CGPoint(x: 792, y: 544), control1: CGPoint(x: 748, y: 430), control2: CGPoint(x: 792, y: 474))
        p.addLine(to: CGPoint(x: 792, y: 636))
        p.addCurve(to: CGPoint(x: 738, y: 732), control1: CGPoint(x: 792, y: 680), control2: CGPoint(x: 774, y: 713))
        p.addCurve(to: CGPoint(x: 758, y: 784), control1: CGPoint(x: 738, y: 750), control2: CGPoint(x: 746, y: 769))
        p.addCurve(to: CGPoint(x: 746, y: 802), control1: CGPoint(x: 768, y: 797), control2: CGPoint(x: 759, y: 804))
        p.addCurve(to: CGPoint(x: 646, y: 750), control1: CGPoint(x: 716, y: 797), control2: CGPoint(x: 674, y: 774))
        p.addLine(to: CGPoint(x: 466, y: 750))
        p.addCurve(to: CGPoint(x: 352, y: 636), control1: CGPoint(x: 396, y: 750), control2: CGPoint(x: 352, y: 706))
        p.addLine(to: CGPoint(x: 352, y: 544))
        p.addCurve(to: CGPoint(x: 466, y: 430), control1: CGPoint(x: 352, y: 474), control2: CGPoint(x: 396, y: 430))
        p.closeSubpath()
        return p
    }()

    static let waveform: CGPath = {
        let p = CGMutablePath()
        for (x, height) in [(360.0, 86.0), (462, 182), (564, 126)] {
            p.addRoundedRect(in: CGRect(x: x, y: 408 - height / 2, width: 46, height: height), cornerWidth: 23, cornerHeight: 23)
        }
        return p
    }()

    static let captions: CGPath = {
        let p = CGMutablePath()
        for (y, width) in [(620.0, 214.0), (682, 148)] {
            p.addRoundedRect(in: CGRect(x: 456, y: y, width: width, height: 30), cornerWidth: 15, cornerHeight: 15)
        }
        return p
    }()

    static let voiceMark = voiceBubble.subtracting(waveform)
    static let captionMark = captionBubble.subtracting(captions)

    /// The separating gap replaces the color artwork's layering in one-color uses.
    static let mark: CGPath = {
        let clearance = voiceBubble.union(voiceBubble.copy(strokingWithWidth: 42, lineCap: .round, lineJoin: .round, miterLimit: 1))
        return captionMark.subtracting(clearance).union(voiceMark)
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
        ZStack {
            let tile = RoundedRectangle(cornerRadius: 185.4, style: .continuous)
            tile.fill(LinearGradient(colors: [palette.top, palette.bottom], startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay {
                    tile.fill(RadialGradient(colors: [.white.opacity(0.15), .clear], center: UnitPoint(x: 0.24, y: 0.02),
                                             startRadius: 0, endRadius: 760))
                    tile.strokeBorder(LinearGradient(colors: [.white.opacity(0.34), .white.opacity(0.02)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: 2)
                }
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(small ? 0.12 : 0.18), radius: small ? 8 : 16, y: small ? 4 : 12)
            artwork
                .offset(y: -12)
        }
        .frame(width: 1024, height: 1024)
    }

    private var artwork: some View {
        ZStack {
            Path(PatterBrand.captionBubble)
                .fill(LinearGradient(colors: [.white.opacity(0.95), palette.tint], startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: palette.bottom.opacity(small ? 0 : 0.45), radius: 12, y: 12)
            Path(PatterBrand.captions).fill(palette.ink.opacity(0.70))
            Path(PatterBrand.voiceBubble)
                .fill(LinearGradient(colors: [.white, Color(white: 0.96)], startPoint: .top, endPoint: .bottom))
                .shadow(color: palette.bottom.opacity(small ? 0 : 0.40), radius: 14, y: 12)
            Path(PatterBrand.waveform)
                .fill(LinearGradient(colors: [palette.top, palette.ink], startPoint: .top, endPoint: .bottom))
        }
        .frame(width: 1024, height: 1024)
    }
}

/// AppKit handles light, dark and selected colors. Activity appears in the empty
/// upper-right corner, leaving the two-bubble brand silhouette intact.
enum StatusGlyph {
    static let size = NSSize(width: 20, height: 18)

    static func image(active: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setFillColor(NSColor.black.cgColor)
            context.addPath(PatterBrand.fittedMark(in: CGRect(x: 0, y: 0.5, width: 18, height: 17)))
            context.fillPath()
            if active { context.fillEllipse(in: CGRect(x: 17, y: 0.5, width: 3, height: 3)) }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Patter"
        return image
    }
}
