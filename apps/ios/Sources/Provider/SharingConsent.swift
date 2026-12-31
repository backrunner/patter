import UIKit

@MainActor protocol SharingAuthorizing: Sendable {
    func require(_ kind: SharingConsent.Payload, at url: URL) async throws
    func revoke()
}

/// Permission is scoped to one origin and payload type, and lasts only for this launch.
@MainActor final class SharingConsent: SharingAuthorizing {
    enum Payload: Hashable {
        case text, audio, media, image, credentials, videoLink
        var title: String {
            switch self {
            case .text: l("Share text?", "允许发送文字？")
            case .media: l("Send audio from this file?", "发送文件中的声音？")
            case .audio: l("Share audio?", "允许发送录音？")
            case .image: l("Share this image?", "允许发送图片？")
            case .credentials: l("Connect to this server?", "允许连接此服务器？")
            case .videoLink: l("Transcribe with Gemini?", "使用 Gemini 转写？")
            }
        }
        var detail: String {
            switch self {
            case .text: l("Text, including any text read from photos, will be sent to", "文字（包括从照片中识别的内容）将发送至")
            case .media: l("Speech segments from imported audio or video will be sent to", "从导入音频或视频中提取的语音片段将发送至")
            case .audio: l("Audio from the microphone will be sent to", "麦克风采集的音频将发送至")
            case .image: l("The full image, including details in the background, will be sent to", "整张图片（包括背景细节）将发送至")
            case .credentials: l("The connection will use your configured credential at", "将使用配置的凭据访问")
            case .videoLink: l("Gemini may charge for processing. Patter will send the public YouTube link and source language to",
                               "Gemini 可能按用量收费。公开视频链接和原文语言将发送至")
            }
        }
    }
    struct Scope: Hashable {
        let origin: String
        let kind: Payload
    }
    private struct Request {
        let id: UUID
        let scope: Scope
        let reply: CheckedContinuation<Void, Error>
    }
    private var granted = Set<Scope>()
    private var pending: [Request] = []
    private var alert: UIAlertController?
    private var active: UUID?
    private var presentation: Task<Void, Never>?

    func revoke() {
        presentation?.cancel()
        presentation = nil
        granted.removeAll()
        alert?.dismiss(animated: false)
        active = nil
        alert = nil
        let requests = pending
        pending = []
        for request in requests { request.reply.resume(throwing: CancellationError()) }
    }

    func require(_ kind: Payload, at url: URL) async throws {
        try Task.checkCancellation()
        guard !url.origin.isEmpty else { throw PatterError(l("Invalid server address.", "服务器地址无效。")) }
        let scope = Scope(origin: url.origin, kind: kind)
        guard !granted.contains(scope) else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending.append(Request(id: id, scope: scope, reply: continuation))
                presentNext()
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
        try Task.checkCancellation()
    }

    private func cancel(_ id: UUID) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        pending.remove(at: index).reply.resume(throwing: CancellationError())
        if id == active {
            presentation?.cancel()
            presentation = nil
            alert?.dismiss(animated: false)
            alert = nil
            active = nil
            presentNext()
        }
    }

    private func presentNext() {
        guard active == nil, let request = pending.first else { return }
        active = request.id
        presentation = Task { [weak self, id = request.id] in
            // Photo pickers, Files and settings can still be dismissing. A
            // rejected presentation must never leave its continuation pending.
            for _ in 0..<60 {
                guard self?.active == id, !Task.isCancelled else { return }
                if let presenter = self?.presenter(), let controller = self?.present(id, on: presenter) {
                    while self?.active == id, !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        if controller.presentingViewController == nil {
                            self?.resolve(id, allow: false)
                            return
                        }
                    }
                    return
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            self?.resolve(id, allow: false)
        }
    }

    private func presenter() -> UIViewController? {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              var presenter = scene.keyWindow?.rootViewController else { return nil }
        while let next = presenter.presentedViewController {
            guard !next.isBeingDismissed, !next.isBeingPresented, !(next is UIAlertController) else { return nil }
            presenter = next
        }
        guard presenter.viewIfLoaded?.window != nil, presenter.transitionCoordinator == nil else { return nil }
        return presenter
    }

    private func present(_ id: UUID, on presenter: UIViewController) -> UIAlertController? {
        guard let request = pending.first, request.id == id else { return nil }
        let scope = request.scope
        let message = scope.kind.detail + "\n" + scope.origin + "\n\n"
            + l("Permission ends when Patter goes into the background. You can revoke it in Settings.",
                "切到后台后授权失效，也可随时在设置中撤销。")
        let controller = UIAlertController(title: scope.kind.title, message: message, preferredStyle: .alert)
        controller.addAction(UIAlertAction(title: l("Don’t send", "不发送"), style: .cancel) { [weak self] _ in
            self?.resolve(id, allow: false)
        })
        controller.addAction(UIAlertAction(title: l("Allow this session", "本次使用期间允许"), style: .default) { [weak self] _ in
            self?.resolve(id, allow: true)
        })
        alert = controller
        presenter.present(controller, animated: true)
        return controller
    }

    private func resolve(_ id: UUID, allow: Bool) {
        guard id == active, let scope = pending.first?.scope else { return }
        presentation?.cancel()
        presentation = nil
        if allow { granted.insert(scope) }
        let matches = pending.filter { $0.scope == scope }
        pending.removeAll { $0.scope == scope }
        alert = nil
        for request in matches {
            if allow { request.reply.resume() }
            else { request.reply.resume(throwing: PatterError(l("Sharing declined. No data was sent for this request.", "已拒绝，本次请求没有发送数据。"))) }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard active == id else { return }
            active = nil
            presentNext()
        }
    }
}
