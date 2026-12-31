// Invoked by scripts/render-icon, compiled with the application's BrandArtwork.swift.
import AppKit
import SwiftUI

@MainActor
private func png(_ view: some View, size: CGSize, scale: CGFloat = 1, opaque: Bool = false) throws -> Data {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = scale
    renderer.isOpaque = opaque
    guard let image = renderer.cgImage,
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw NSError(domain: "render-icon", code: 1)
    }
    return data
}

@MainActor
private func icon(pixels: Int, palette: PatterIconPalette = PatterBrand.palette) throws -> Data {
    try png(PatterAppIcon(small: pixels <= 64, palette: palette), size: CGSize(width: 1024, height: 1024), scale: CGFloat(pixels) / 1024)
}

/// SVG export walks the same path AppKit draws; there is no second master to edit.
private func svg(fill: String) -> String {
    var commands: [String] = []
    func point(_ point: CGPoint) -> String { String(format: "%.3f %.3f", point.x, point.y) }
    PatterBrand.mark.applyWithBlock { pointer in
        let element = pointer.pointee
        switch element.type {
        case .moveToPoint: commands.append("M" + point(element.points[0]))
        case .addLineToPoint: commands.append("L" + point(element.points[0]))
        case .addQuadCurveToPoint: commands.append("Q" + point(element.points[0]) + " " + point(element.points[1]))
        case .addCurveToPoint: commands.append("C" + (0..<3).map { point(element.points[$0]) }.joined(separator: " "))
        case .closeSubpath: commands.append("Z")
        @unknown default: break
        }
    }
    return """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="160 160 704 704" fill="\(fill)">
      <title>Patter</title>
      <path d="\(commands.joined(separator: " "))"/>
    </svg>

    """
}

private struct ReviewSheet: View {
    private let ink = Color(red: 0.10, green: 0.17, blue: 0.15)

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(alignment: .firstTextBaseline) {
                Text("Patter").font(.system(size: 36, weight: .semibold, design: .rounded))
                Spacer()
                Text("听见声音 · 看懂语言").font(.system(size: 17, weight: .medium))
            }
            HStack(spacing: 20) {
                preview(on: Color(red: 0.98, green: 0.99, blue: 0.98))
                preview(on: Color(red: 0.09, green: 0.13, blue: 0.12))
            }
            HStack(alignment: .bottom, spacing: 28) {
                ForEach([16, 32, 48, 64, 128], id: \.self) { size in
                    VStack(spacing: 10) {
                        PatterAppIcon(small: size <= 64)
                            .scaleEffect(CGFloat(size) / 1024)
                            .frame(width: CGFloat(size), height: CGFloat(size))
                        Text("\(size) pt").font(.system(size: 11)).foregroundStyle(ink.opacity(0.6))
                    }
                }
                Spacer()
                Path(PatterBrand.fittedMark(in: CGRect(x: 0, y: 0, width: 60, height: 60)))
                    .fill(PatterBrand.palette.ink).frame(width: 60, height: 60).padding(.bottom, 24)
            }
            HStack(spacing: 20) {
                tray(on: Color(red: 0.89, green: 0.94, blue: 0.91), foreground: ink)
                tray(on: Color(red: 0.09, green: 0.13, blue: 0.12), foreground: .white)
            }
        }
        .foregroundStyle(ink)
        .padding(36)
        .frame(width: 840, height: 710)
        .background(Color(red: 0.95, green: 0.97, blue: 0.96))
    }

    private func preview(on background: Color) -> some View {
        PatterAppIcon().scaleEffect(0.28).frame(width: 374, height: 310)
            .background(background, in: RoundedRectangle(cornerRadius: 22))
    }

    private func tray(on background: Color, foreground: Color) -> some View {
        HStack(spacing: 18) {
            Text("菜单栏").font(.system(size: 12))
            Spacer()
            Image(nsImage: StatusGlyph.image(active: false))
            Image(nsImage: StatusGlyph.image(active: true))
            Divider().frame(height: 16).overlay(foreground.opacity(0.2))
            Image(systemName: "wifi")
            Text("9:41").font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 20).frame(height: 50)
        .background(background, in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct PaletteSheet: View {
    let icons: [PatterIconPalette: NSImage]

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline) {
                Text("Patter").font(.system(size: 34, weight: .semibold, design: .rounded))
                Spacer()
                Text("听见声音 · 看懂语言").font(.system(size: 16, weight: .medium))
            }
            HStack(spacing: 24) {
                ForEach(PatterIconPalette.allCases, id: \.self) { palette in
                    VStack(spacing: 4) {
                        if let icon = icons[palette] {
                            Image(nsImage: icon).resizable().interpolation(.high)
                                .frame(width: 348, height: 348).frame(width: 372, height: 350)
                        }
                        Text(palette.title).font(.system(size: 18, weight: .medium))
                    }
                }
            }
            HStack(spacing: 18) {
                Text("菜单栏").font(.system(size: 12))
                Image(nsImage: StatusGlyph.image(active: false))
                Image(nsImage: StatusGlyph.image(active: true))
                Spacer()
                Text("声音 → 字幕 → 翻译").font(.system(size: 13))
            }
            .padding(.horizontal, 24).frame(height: 44)
            .background(Color.white.opacity(0.7), in: Capsule())
        }
        .padding(36).frame(width: 840, height: 560)
        .foregroundStyle(Color(red: 0.10, green: 0.17, blue: 0.15))
        .background(Color(red: 0.94, green: 0.97, blue: 0.96))
    }
}

@main
enum RenderIcon {
    @MainActor static func main() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--ios"] {
            // iOS supplies the outer mask and the dark appearance's background.
            let brand = PatterBrand.regular
            let assets = root.appending(path: "apps/ios/Resources/Patter.xcassets")
            let directory = assets.appending(path: "AppIcon.appiconset")
            let size = CGSize(width: 1024, height: 1024)
            for variant in ["Patter", "PatterDark", "PatterTinted"] {
                let tile = ZStack {
                    if variant == "PatterTinted" {
                        Color.black
                        Path(brand.first).fill(.white)
                        Path(brand.second).fill(LinearGradient(colors: [Color(white: 0.88), Color(white: 0.68)],
                                                                startPoint: .top, endPoint: .bottom))
                    } else {
                        if variant == "Patter" {
                            LinearGradient(colors: [.white, Color(red: 0.96, green: 0.995, blue: 0.99),
                                                    Color(red: 0.85, green: 0.94, blue: 0.94)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                        Path(brand.first).fill(PatterBrand.palette.firstQuote)
                        Path(brand.second).fill(PatterBrand.palette.secondQuote)
                    }
                }.frame(width: size.width, height: size.height).scaleEffect(1.06)
                try png(tile, size: size, opaque: variant != "PatterDark")
                    .write(to: directory.appending(path: variant + ".png"))
            }
            // The launch screen shows the same fixed wordmark and tint as
            // Translate. The system renders it before SwiftUI is running.
            for dark in [false, true] {
                let suffix = dark ? "Dark.png" : ".png"
                let titleSize = CGSize(width: 120, height: 32)
                let title = BrandTitle(font: .system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(dark ? Color.white : Color.black)
                    .frame(width: titleSize.width, height: titleSize.height, alignment: .leading)
                try png(title, size: titleSize, scale: 3)
                    .write(to: assets.appending(path: "LaunchTitle.imageset/LaunchTitle" + suffix))
                let color = dark ? Color(red: 0.075, green: 0.522, blue: 0.408) : PatterBrand.palette.ink
                let tint = LinearGradient(colors: [color.opacity(dark ? 0.14 : 0.075), .clear],
                                          startPoint: .top, endPoint: .init(x: 0.5, y: 0.58))
                try png(tint, size: CGSize(width: 4, height: 512))
                    .write(to: assets.appending(path: "LaunchTint.imageset/LaunchTint" + suffix))
            }
            return
        }
        if args.count == 2, args[0] == "--sheet" {
            let directory = URL(fileURLWithPath: args[1])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for size in [16, 32, 48, 64, 128, 256, 512, 1024] {
                try icon(pixels: size).write(to: directory.appending(path: "icon-\(size).png"))
            }
            var candidates: [PatterIconPalette: NSImage] = [:]
            for palette in PatterIconPalette.allCases {
                let data = try icon(pixels: 1024, palette: palette)
                try data.write(to: directory.appending(path: "candidate-\(palette.rawValue).png"))
                candidates[palette] = NSImage(data: data)
            }
            try png(PaletteSheet(icons: candidates), size: CGSize(width: 840, height: 560), scale: 2)
                .write(to: directory.appending(path: "palette-sheet.png"))
            try png(ReviewSheet(), size: CGSize(width: 840, height: 710), scale: 2)
                .write(to: directory.appending(path: "brand-sheet.png"))
            return
        }
        guard args.isEmpty || (args.count == 2 && args[0] == "--iconset") else {
            throw NSError(domain: "Usage: scripts/render-icon [--ios | --sheet DIR | --iconset DIR]", code: 2)
        }
        let resources = root.appending(path: "apps/macos/Resources/Assets")
        try icon(pixels: 1024).write(to: resources.appending(path: "Patter.png"), options: .atomic)
        try png(PatterAppIcon(small: true), size: CGSize(width: 1024, height: 1024))
            .write(to: resources.appending(path: "PatterSmall.png"), options: .atomic)
        try svg(fill: "#066E57").write(to: resources.appending(path: "PatterLogo.svg"), atomically: true, encoding: .utf8)
        try svg(fill: "currentColor").write(to: resources.appending(path: "PatterTemplate.svg"), atomically: true, encoding: .utf8)
        let chrome = root.appending(path: "extensions/chrome/icons")
        for size in [16, 32, 48, 128] {
            try icon(pixels: size).write(to: chrome.appending(path: "\(size).png"), options: .atomic)
        }
        if args.count == 2 {
            let directory = URL(fileURLWithPath: args[1])
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for points in [16, 32, 128, 256, 512] {
                for scale in [1, 2] {
                    let suffix = scale == 2 ? "@2x" : ""
                    try icon(pixels: points * scale).write(to: directory.appending(path: "icon_\(points)x\(points)\(suffix).png"))
                }
            }
        }
    }
}
