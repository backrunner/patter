import CoreGraphics

/// Vision includes line spacing in its boxes. On uniform surfaces, tighten the
/// replacement area to the visible glyphs. Keep Vision's layout on photos.
enum ScreenTextGeometry {
    static func refine(_ lines: [ScreenText], in image: CGImage) -> [ScreenText] {
        guard !lines.isEmpty else { return [] }
        let scale = min(1, 1800 / CGFloat(max(image.width, image.height)))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let storage = context.data else { return lines }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let stride = context.bytesPerRow
        let pixels = storage.assumingMemoryBound(to: UInt8.self)
        return withExtendedLifetime(context) {
            lines.map { line in
                let bounds = line.bounds
                let left = max(0, Int(floor(bounds.minX * CGFloat(width))))
                let right = min(width, Int(ceil(bounds.maxX * CGFloat(width))))
                let top = max(0, Int(floor((1 - bounds.maxY) * CGFloat(height))))
                let bottom = min(height, Int(ceil((1 - bounds.minY) * CGFloat(height))))
                guard right - left >= 8, bottom - top >= 7 else { return line }
                // The top and bottom rim usually fall in the line leading.
                var rim = [Int]()
                for n in 0..<12 {
                    let x = left + (right - left - 1) * n / 11
                    rim.append(Int(pixels[top * stride + x]))
                    rim.append(Int(pixels[(bottom - 1) * stride + x]))
                }
                rim.sort()
                guard rim[21] - rim[2] <= 18 else { return line }
                let background = rim[12]
                var xMin = right, xMax = left, yMin = bottom, yMax = top, ink = 0
                for y in top..<bottom {
                    let row = pixels.advanced(by: y * stride)
                    for x in left..<right where abs(Int(row[x]) - background) >= 45 {
                        xMin = min(xMin, x)
                        xMax = max(xMax, x)
                        yMin = min(yMin, y)
                        yMax = max(yMax, y)
                        ink += 1
                    }
                }
                let w = xMax - xMin + 1, h = yMax - yMin + 1
                let density = Double(ink) / Double((right - left) * (bottom - top))
                guard density > 0.015, density < 0.65,
                      w * 10 >= (right - left) * 7, h * 2 >= bottom - top else { return line }
                let fitted = CGRect(x: CGFloat(xMin) / CGFloat(width), y: CGFloat(height - yMax - 1) / CGFloat(height),
                                    width: CGFloat(w) / CGFloat(width), height: CGFloat(h) / CGFloat(height))
                return ScreenText(id: line.id, text: line.text, bounds: fitted, translation: line.translation, lineCount: line.lineCount)
            }
        }
    }
}

