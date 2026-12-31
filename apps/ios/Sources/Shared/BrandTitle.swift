import SwiftUI

struct BrandMark: View {
    var size: CGFloat = 32
    var body: some View {
        let brand = PatterBrand.compact
        ZStack {
            Path(brand.first).fill(PatterBrand.palette.firstQuote)
            Path(brand.second).fill(PatterBrand.palette.secondQuote)
        }
        .frame(width: 1024, height: 1024)
        .scaleEffect(size / 640)
        .frame(width: size, height: size * 0.85)
        .accessibilityHidden(true)
    }
}

struct BrandTitle: View {
    var font: Font = .system(.title2, design: .rounded, weight: .bold)
    var body: some View {
        HStack(spacing: 8) {
            BrandMark(size: 30)
            Text("Patter").font(font).tracking(-0.7)
        }
        .fixedSize()
        .accessibilityAddTraits(.isHeader)
    }
}
