import SwiftUI
import UniformTypeIdentifiers

/// Make the image only when a share destination requests it. Reuse the same
/// label layout as the viewer, independent of its current zoom or scroll offset.
struct TranslatedPhoto: Transferable {
    let image: CGImage
    let lines: [PhotoLine]

    func png() async throws -> Data {
        try Task.checkCancellation()
        let rendered = await MainActor.run {
            let canvas = PhotoCanvas.ZoomView(image: image)
            canvas.setLines(lines.filter { !$0.result.isEmpty })
            return canvas.renderedImage()
        }
        try Task.checkCancellation()
        guard let data = rendered.pngData() else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { item in try await item.png() }
            .suggestedFileName("Patter.png")
    }
}

struct PhotoShareButton: View {
    let work: PhotoWorkspace

    var body: some View {
        if work.mode != .visual && work.lines.contains(where: { $0.bounds != nil && !$0.result.isEmpty }) {
            Menu {
                let photo = TranslatedPhoto(image: work.input.image, lines: work.lines)
                let title = l("Translated image", "译文图片")
                ShareLink(item: photo, preview: SharePreview(title)) {
                    Label(title, systemImage: "photo")
                }.accessibilityIdentifier("photo.share.image")
                ShareLink(item: work.translated) {
                    Label(l("Translated text", "译文文字"), systemImage: "text.alignleft")
                }
            } label: { icon }
            .accessibilityIdentifier("photo.share")
        } else {
            ShareLink(item: work.translated) { icon }
        }
    }

    private var icon: some View {
        Image(systemName: "square.and.arrow.up")
            .frame(width: 44, height: 44)
            .accessibilityLabel(l("Share", "分享"))
    }
}
