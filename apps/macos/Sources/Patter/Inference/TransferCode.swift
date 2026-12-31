import CoreImage.CIFilterBuiltins
import Foundation

/// Generate a code locally. Never send pairing invitations or encrypted
/// settings to a QR service or persist the rendered image.
enum TransferCode {
    /// Compare the public certificate pin in the same groups on both devices.
    /// Never display the one-time pairing code as part of the fingerprint.
    static func fingerprint(in invitation: String) -> String? {
        guard let parts = URLComponents(string: invitation), parts.scheme == "patter-pair",
              let pin = parts.queryItems?.first(where: { $0.name == "pin" })?.value,
              pin.utf8.count == 64, pin.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return stride(from: 0, to: 64, by: 8)
            .map { String(pin.dropFirst($0).prefix(8)).lowercased() }
            .joined(separator: " ")
    }

    static func image(for value: String) -> CGImage? {
        let bytes = Data(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 2_953 else { return nil }
        let generator = CIFilter.qrCodeGenerator()
        generator.correctionLevel = bytes.count <= 2_331 ? "M" : "L"
        generator.message = bytes
        guard let image = generator.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
