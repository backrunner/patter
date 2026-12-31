import SwiftUI

// Liquid Glass on macOS 26 and later, with material-based equivalents on earlier systems.
// Views use these instead of checking availability themselves.

extension View {
    /// A glass surface in `shape`; translucent material before macOS 26.
    @ViewBuilder func glassSurface<S: Shape>(in shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        if #available(macOS 26, iOS 26, *) {
            glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
        } else {
            background {
                ZStack {
                    shape.fill(.regularMaterial)
                    if let tint { shape.fill(tint.opacity(0.12)) }
                    shape.stroke(.separator, lineWidth: 0.5)
                }
            }
        }
    }

    /// Glass buttons; bordered buttons before macOS 26.
    @ViewBuilder func glassButtonStyle(prominent: Bool = false) -> some View {
        if #available(macOS 26, iOS 26, *) {
            if prominent { buttonStyle(.glassProminent) } else { buttonStyle(.glass) }
        } else {
            if prominent { buttonStyle(.borderedProminent) } else { buttonStyle(.bordered) }
        }
    }

    /// Controls that float over the bottom of scrolling content. On macOS 26 the content
    /// fades beneath them; earlier systems get a bar material with a hairline.
    @ViewBuilder func floatingBar<Content: View>(edge: VerticalEdge = .bottom, @ViewBuilder _ content: () -> Content) -> some View {
        if #available(macOS 26, iOS 26, *) {
            safeAreaBar(edge: edge) { content() }
        } else {
            safeAreaInset(edge: edge, spacing: 0) {
                VStack(spacing: 0) {
                    if edge == .bottom { Divider() }
                    content()
                    if edge == .top { Divider() }
                }.background(.bar)
            }
        }
    }
}

/// Groups neighboring glass shapes so they blend together on macOS 26.
struct GlassGroup<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: Content
    var body: some View {
        if #available(macOS 26, iOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
    }
}
