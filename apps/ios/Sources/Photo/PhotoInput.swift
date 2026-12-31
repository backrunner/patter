import SwiftUI
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers

struct PhotoInput: Identifiable, Hashable {
    let id = UUID()
    let image: CGImage
    var document: PDFPages?
    var page = 0
    var resource: FileAccess?
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// Camera and clipboard images are already decoded. Keep upright pixels
    /// lossless and let UIKit apply orientation, including front-camera mirrors.
    static func upright(_ image: UIImage) async throws -> CGImage {
        try await Task.detached(priority: .userInitiated) {
            if let pixels = image.cgImage, image.imageOrientation == .up,
               max(pixels.width, pixels.height) <= 5120,
               [.none, .noneSkipFirst, .noneSkipLast].contains(pixels.alphaInfo) {
                return pixels
            }
            // UIImage.size is expressed in points after orientation.
            let size = image.size
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else {
                throw TranslationImage.unreadable
            }
            let scale = min(image.scale, 5120 / max(size.width, size.height))
            let bounds = CGRect(x: 0, y: 0, width: max(1, (size.width * scale).rounded()),
                                height: max(1, (size.height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            format.preferredRange = .standard
            let canvas = UIGraphicsImageRenderer(size: bounds.size, format: format)
            let rendered = canvas.image { context in
                UIColor.white.setFill()
                context.fill(bounds)
                image.draw(in: bounds)
            }
            guard let pixels = rendered.cgImage else { throw TranslationImage.unreadable }
            return pixels
        }.value
    }
}

@MainActor @Observable final class PhotoPicker {
    var camera = false
    var album = false
    var files = false
    var selection: PhotosPickerItem?
    var problem: String?
    var busy = false
    var offerSettings = false
    var current: PhotoInput?
    @ObservationIgnored private var task: Task<Void, Never>?
    private var revision = UUID()

    func shoot() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            problem = l("Camera unavailable. Choose a photo from your library.", "相机不可用，请从相册选择图片。")
            return
        }
        Task {
            if await AVCaptureDevice.requestAccess(for: .video) { camera = true }
            else {
                offerSettings = true
                problem = l("Allow camera access in Settings or choose an existing photo.", "请在系统设置中允许访问相机，或从相册选择照片。")
            }
        }
    }

    func open(_ url: URL) {
        load {
            let access = FileAccess(url)
            defer { withExtendedLifetime(access) {} }
            if url.pathExtension.lowercased() == "pdf" {
                let pdf = try PDFPages(url: url)
                return try await PhotoInput(image: pdf.image(0), document: pdf, resource: access)
            }
            return try await PhotoInput(image: TranslationImage.file(url).decode())
        }
    }

    func open(_ item: PhotosPickerItem) {
        load {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw TranslationImage.unreadable }
            return try await PhotoInput(image: TranslationImage.data(data).decode())
        }
    }

    func open(_ image: UIImage) {
        load { try await PhotoInput(image: PhotoInput.upright(image)) }
    }

    private func load(_ operation: @escaping () async throws -> PhotoInput) {
        cancel()
        let id = revision
        busy = true
        problem = nil
        task = Task {
            defer { if id == revision { busy = false; task = nil } }
            do {
                let item = try await operation()
                try Task.checkCancellation()
                if id == revision { current = item }
            } catch {
                if !Task.isCancelled && id == revision { problem = error.localizedDescription }
            }
        }
    }

    func cancel() {
        revision = UUID()
        task?.cancel()
        task = nil
        busy = false
    }
}

struct Camera: UIViewControllerRepresentable {
    let selected: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: Camera
        init(_ parent: Camera) { self.parent = parent }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            parent.dismiss()
            if let image = info[.originalImage] as? UIImage { parent.selected(image) }
        }
    }
}

struct PhotoSources: ViewModifier {
    @Bindable var picker: PhotoPicker
    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $picker.album, selection: $picker.selection, matching: .images)
            .onChange(of: picker.selection) { _, item in
                if let item { picker.open(item); picker.selection = nil }
            }
            .fileImporter(isPresented: $picker.files, allowedContentTypes: [.image, .pdf]) { result in
                if case .success(let url) = result { picker.open(url) }
                else if case .failure(let error) = result, (error as NSError).code != NSUserCancelledError {
                    picker.problem = error.localizedDescription
                }
            }
            .fullScreenCover(isPresented: $picker.camera) { Camera(selected: picker.open).ignoresSafeArea() }
            .alert(l("Photo translation", "图片翻译"), isPresented: Binding(
                get: { picker.problem != nil }, set: { if !$0 { picker.problem = nil } }
            )) {
                Button(l("Choose photo", "选择照片")) { picker.album = true }
                if picker.offerSettings {
                    Button(l("Open Settings", "打开系统设置")) { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                }
                Button(l("Cancel", "取消"), role: .cancel) { picker.offerSettings = false }
            } message: { Text(picker.problem ?? "") }
    }
}
