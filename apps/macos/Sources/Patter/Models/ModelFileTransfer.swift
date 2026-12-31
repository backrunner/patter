import CryptoKit
import Foundation

/// Stream into an untrusted partial file. The model library verifies its full digest before publishing it.
private final class ModelFileTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let path: URL
    private let size: Int64
    private let progress: @Sendable (Int64) -> Void
    private let access: HubAuthorization
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var completion: CheckedContinuation<Void, Error>?
    private var handle: FileHandle?
    private var received: Int64
    private var problem: Error?
    private var lastProgress = Date.distantPast

    init(path: URL, size: Int64, offset: Int64, token: String, progress: @escaping @Sendable (Int64) -> Void) {
        self.path = path
        self.size = size
        self.received = offset
        self.progress = progress
        self.access = HubAuthorization(token)
    }

    func read(from url: URL, configuration: URLSessionConfiguration) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var request = URLRequest(url: url)
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if received > 0 { request.setValue("bytes=\(received)-", forHTTPHeaderField: "Range") }
                configuration.timeoutIntervalForRequest = 45
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                let download = session.dataTask(with: access.authorize(request))
                lock.lock()
                completion = continuation
                task = download
                let alreadyCancelled = cancelled
                lock.unlock()
                download.resume()
                if alreadyCancelled { download.cancel() }
            }
        } onCancel: {
            self.lock.lock()
            self.cancelled = true
            let active = self.task
            self.lock.unlock()
            active?.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        access.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            switch http.statusCode {
            case 200:
                received = 0
            case 206:
                guard let range = http.value(forHTTPHeaderField: "Content-Range"),
                      range == "bytes \(received)-\(size - 1)/\(size)" else { throw URLError(.badServerResponse) }
            default:
                throw PatterError(l("Model download failed", "模型下载失败") + " · HTTP \(http.statusCode)")
            }
            if !FileManager.default.fileExists(atPath: path.path) {
                guard FileManager.default.createFile(atPath: path.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            }
            let file = try FileHandle(forWritingTo: path)
            handle = file
            try file.truncate(atOffset: UInt64(received))
            try file.seek(toOffset: UInt64(received))
            progress(received)
            completionHandler(.allow)
        } catch {
            problem = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            guard problem == nil, let file = handle, Int64(data.count) <= size - received else { throw URLError(.dataLengthExceedsMaximum) }
            try file.write(contentsOf: data)
            received += Int64(data.count)
            if received == size || Date().timeIntervalSince(lastProgress) >= 0.4 {
                lastProgress = Date()
                progress(received)
            }
        } catch {
            if problem == nil { problem = error }
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        do { try handle?.close() } catch { if problem == nil { problem = error } }
        handle = nil
        self.lock.lock()
        self.task = nil
        let callback = completion
        completion = nil
        let stopped = cancelled
        self.lock.unlock()
        session.finishTasksAndInvalidate()
        if stopped { callback?.resume(throwing: CancellationError()) }
        else if let error = problem ?? error { callback?.resume(throwing: error) }
        else if received != size { callback?.resume(throwing: URLError(.networkConnectionLost)) }
        else { callback?.resume() }
    }
}

enum ModelTransfer {
    static func verify(_ url: URL, asset: ModelPreset.Asset) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var blobHash = Insecure.SHA1()
        if asset.gitBlobSHA1 != nil { blobHash.update(data: Data("blob \(asset.size)\0".utf8)) }
        var size: Int64 = 0
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            size += Int64(data.count)
            if asset.gitBlobSHA1 != nil { blobHash.update(data: data) } else { hash.update(data: data) }
        }
        let bytes = asset.gitBlobSHA1 == nil ? Array(hash.finalize()) : Array(blobHash.finalize())
        let digest = bytes.map { String(format: "%02x", $0) }.joined()
        guard size == asset.size, digest == (asset.gitBlobSHA1 ?? asset.sha256) else {
            throw PatterError(l("File verification failed", "模型文件校验失败") + " · " + asset.path)
        }
    }

    static func retrieve(_ asset: ModelPreset.Asset, at path: URL, token: String = "", configuration: URLSessionConfiguration = .ephemeral,
                         progress: @escaping @Sendable (Int64) -> Void) async throws {
        var offset = Int64((try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        if offset > asset.size { try FileManager.default.removeItem(at: path); offset = 0 }
        if offset == asset.size { return }
        let job = ModelFileTransfer(path: path, size: asset.size, offset: offset, token: token, progress: progress)
        try await job.read(from: asset.url, configuration: configuration)
    }
}
