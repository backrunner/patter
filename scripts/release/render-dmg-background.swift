#!/usr/bin/env swift
// Render the Patter DMG install window background:
//   background.png (660x400) and background@2x.png (1320x800)
// Next to each other so dmgbuild compiles the HiDPI TIFF pair.
// Usage: swift scripts/release/render-dmg-background.swift <outdir>
import AppKit
import ImageIO
import UniformTypeIdentifiers

let W: CGFloat = 660
let H: CGFloat = 400
// Icon view layout, mirrored in scripts/release/dmg-settings.py (top-left origin).
let appIcon = CGPoint(x: 185, y: 174)
let appsIcon = CGPoint(x: 475, y: 174)

// Patter Jade palette (mirrors BrandArtwork.swift)
let bgTop = NSColor(calibratedRed: 0.96, green: 0.99, blue: 0.975, alpha: 1)
let bgBottom = NSColor(calibratedRed: 0.89, green: 0.95, blue: 0.925, alpha: 1)
let accent = NSColor(calibratedRed: 0.025, green: 0.43, blue: 0.34, alpha: 1)
let accentLight = NSColor(calibratedRed: 0.12, green: 0.74, blue: 0.54, alpha: 1)
let ink = NSColor(calibratedRed: 0.08, green: 0.16, blue: 0.14, alpha: 1)
let muted = NSColor(calibratedRed: 0.33, green: 0.44, blue: 0.41, alpha: 1)

func draw(_ ctx: CGContext) {
    func y(_ top: CGFloat) -> CGFloat { H - top }

    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let gradient = CGGradient(
        colorsSpace: space,
        colors: [bgTop.cgColor, bgBottom.cgColor] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: W / 2, y: H),
        end: CGPoint(x: W / 2, y: 0),
        options: []
    )

    // Subtle jade glow behind the app drop zone.
    let glow = CGGradient(
        colorsSpace: space,
        colors: [accentLight.withAlphaComponent(0.14).cgColor, accentLight.withAlphaComponent(0).cgColor] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: appIcon.x, y: y(appIcon.y)),
        startRadius: 0,
        endCenter: CGPoint(x: appIcon.x, y: y(appIcon.y)),
        endRadius: 145,
        options: []
    )

    // Soft dashed rounded card around the Applications target.
    let targetCard = CGRect(x: appsIcon.x - 68, y: y(appsIcon.y + 68), width: 136, height: 136)
    ctx.saveGState()
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.45).cgColor)
    ctx.addPath(CGPath(roundedRect: targetCard, cornerWidth: 26, cornerHeight: 26, transform: nil))
    ctx.fillPath()
    ctx.setStrokeColor(accent.withAlphaComponent(0.24).cgColor)
    ctx.setLineWidth(1.5)
    ctx.setLineDash(phase: 0, lengths: [6, 5])
    ctx.addPath(CGPath(roundedRect: targetCard, cornerWidth: 26, cornerHeight: 26, transform: nil))
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp arrow from Patter.app to Applications.
    let arrowY = y(appIcon.y)
    let arrowStart = appIcon.x + 86
    let arrowEnd = appsIcon.x - 94
    ctx.saveGState()
    ctx.setStrokeColor(accent.withAlphaComponent(0.85).cgColor)
    ctx.setLineWidth(3.5)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: arrowStart, y: arrowY))
    ctx.addLine(to: CGPoint(x: arrowEnd, y: arrowY))
    ctx.strokePath()
    ctx.beginPath()
    ctx.move(to: CGPoint(x: arrowEnd - 14, y: arrowY + 10))
    ctx.addLine(to: CGPoint(x: arrowEnd, y: arrowY))
    ctx.addLine(to: CGPoint(x: arrowEnd - 14, y: arrowY - 10))
    ctx.strokePath()
    ctx.restoreGState()

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    func centered(_ string: String, _ top: CGFloat, _ font: NSFont, _ color: NSColor) {
        let label = NSAttributedString(string: string, attributes: [
            .font: font,
            .foregroundColor: color,
        ])
        let size = label.size()
        label.draw(at: CGPoint(x: (W - size.width) / 2, y: y(top) - size.height))
    }
    centered("Patter", 34, NSFont.systemFont(ofSize: 22, weight: .semibold), ink)
    centered("Drag Patter to Applications to install", 316, NSFont.systemFont(ofSize: 14, weight: .semibold), ink)
    centered("Apple Silicon · macOS 14.2+", 344, NSFont.systemFont(ofSize: 12, weight: .regular), muted)
    NSGraphicsContext.restoreGraphicsState()
}

func writePNG(_ image: CGImage, to url: URL) {
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil
    ) else { fatalError("Cannot create \(url.path)") }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        fatalError("Cannot write \(url.path)")
    }
}

let outdir = URL(
    fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".",
    isDirectory: true
)
try FileManager.default.createDirectory(at: outdir, withIntermediateDirectories: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let master = CGContext(
    data: nil, width: Int(W * 4), height: Int(H * 4), bitsPerComponent: 8,
    bytesPerRow: Int(W * 4) * 4, space: space,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
)!
master.scaleBy(x: 4, y: 4)
draw(master)
let image = master.makeImage()!
for scale in [1, 2] {
    let ctx = CGContext(
        data: nil, width: Int(W) * scale, height: Int(H) * scale, bitsPerComponent: 8,
        bytesPerRow: Int(W) * scale * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: W * CGFloat(scale), height: H * CGFloat(scale)))
    let name = scale == 2 ? "background@2x.png" : "background.png"
    writePNG(ctx.makeImage()!, to: outdir.appendingPathComponent(name))
}
print("DMG background written to \(outdir.path)")
