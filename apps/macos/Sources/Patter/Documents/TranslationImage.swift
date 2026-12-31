import Foundation
import ImageIO
#if os(macOS)
import AppKit
import SwiftUI
#endif
import UniformTypeIdentifiers

/// A local file or a snapshot of the image bytes. Never follow a URL from webpage text.
enum TranslationImage: Sendable {
    case file(URL)
    case data(Data)

    static func accepts(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
            || (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType?.conforms(to: .image)) == true
    }

    #if os(macOS)
    @MainActor static func pasted(_ board: NSPasteboard = .general) throws -> TranslationImage? {
        try PasteboardExchange.checkPrivacy(board)
        if board.types?.contains(.fileURL) == true,
           let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           let file = urls.first(where: accepts) { return .file(file) }
        let types = board.types ?? []
        for type in [.png, .tiff] + types where types.contains(type) && UTType(type.rawValue)?.conforms(to: .image) == true {
            if let data = board.data(forType: type), !data.isEmpty { return .data(data) }
        }
        return nil
    }

    #endif

    static var unreadable: PatterError { PatterError(l("The image could not be opened.", "无法打开这张图片。")) }
    static var missing: PatterError { PatterError(l("Copy an image or screenshot first.", "请先复制图片或截图。")) }

    /// Decode away from the UI, respecting EXIF rotation and bounding large photos before rendering.
    func decode() async throws -> CGImage {
        try await Task.detached(priority: .userInitiated) {
            let source: CGImageSource?
            switch self {
            case .file(let url):
                guard url.isFileURL else { throw Self.unreadable }
                source = CGImageSourceCreateWithURL(url as CFURL, nil)
            case .data(let data):
                source = CGImageSourceCreateWithData(data as CFData, nil)
            }
            guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 5120
            ] as CFDictionary) else { throw Self.unreadable }
            return image
        }.value
    }
}

#if os(macOS)
extension View {
    /// File drops from Finder and inline image drops from apps such as Safari.
    func translationDrop(allowPDF: Bool = false, receive: @escaping @MainActor (Result<TranslationImage, Error>) -> Void) -> some View {
        modifier(TranslationDrop(allowPDF: allowPDF, receive: receive))
    }
}

private struct TranslationDrop: ViewModifier {
    let allowPDF: Bool
    let receive: @MainActor (Result<TranslationImage, Error>) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        content.overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.patter, lineWidth: 2).padding(4).allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .image], isTargeted: $targeted) { providers in
            guard let provider = providers.first else { return false }
            let file = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            let imageType = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            guard let type = file ? UTType.fileURL.identifier : imageType else { return false }
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                Task { @MainActor in
                    guard let data else { receive(.failure(error ?? TranslationImage.unreadable)); return }
                    if file {
                        guard let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL,
                              TranslationImage.accepts(url) || (allowPDF && url.pathExtension.lowercased() == "pdf") else {
                            receive(.failure(TranslationImage.unreadable))
                            return
                        }
                        receive(.success(.file(url)))
                    } else { receive(.success(.data(data))) }
                }
            }
            return true
        }
    }
}
#endif
