import CoreImage
import PhotosUI
import SwiftUI

/// Accept one code at a time. Parsing an image never opens its payload,
/// authorizes a host, or forwards the screenshot to an OCR provider.
enum CodePhoto {
    static func read(_ image: CGImage) throws -> String {
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil,
                                  options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        guard let features = detector?.features(in: CIImage(cgImage: image)) as? [CIQRCodeFeature],
              features.count == 1, let value = features.first?.messageString, !value.isEmpty else {
            throw PatterError(l("Choose a clear image containing one QR code.", "请选择仅含一个清晰二维码的图片。"))
        }
        return value
    }
}

struct CodePhotoButton: View {
    @Binding var problem: String?
    let accept: (String) -> Void
    @State private var selection: PhotosPickerItem?
    @State private var reading = false

    var body: some View {
        PhotosPicker(selection: $selection, matching: .images) {
            if reading { ProgressView() }
            else { Label(l("QR code from Photos", "从相册读取二维码"), systemImage: "photo") }
        }
        .disabled(reading)
        .accessibilityIdentifier("qr.photo")
        .task(id: selection) {
            guard let selection else { return }
            reading = true
            problem = nil
            defer { reading = false; self.selection = nil }
            do {
                guard let data = try await selection.loadTransferable(type: Data.self) else { throw TranslationImage.unreadable }
                let image = try await TranslationImage.data(data).decode()
                try Task.checkCancellation()
                let code = try await Task.detached { try CodePhoto.read(image) }.value
                try Task.checkCancellation()
                accept(code)
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }
}
