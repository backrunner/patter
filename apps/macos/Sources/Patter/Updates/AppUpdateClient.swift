import Foundation

private final class ChunkedUpdateDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let validateResponse: @Sendable (URLResponse) throws -> Void
    private let maxBytes: Int64
    private let onChunk: (Data) throws -> Void
    private let lock = NSLock()
    private var totalReceived: Int64 = 0
    private var failure: Error?
    private var continuation: CheckedContinuation<Int64, Error>?
    private var cancelled = false

    init(maxBytes: Int64,
         validateResponse: @escaping @Sendable (URLResponse) throws -> Void,
         onChunk: @escaping (Data) throws -> Void) {
        self.maxBytes = maxBytes
        self.validateResponse = validateResponse
        self.onChunk = onChunk
    }

    func run(request: URLRequest, in session: URLSession) async throws -> Int64 {
        let task = session.dataTask(with: request)
        task.delegate = self
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { cont in
                let shouldResume = lock.withLock { () -> Bool in
                    if cancelled || Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return false
                    }
                    continuation = cont
                    return true
                }
                if shouldResume { task.resume() } else { task.cancel() }
            }
        } onCancel: {
            lock.withLock { cancelled = true }
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(AppUpdateClient.allowedURL) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        do {
            try validateResponse(response)
            if response.expectedContentLength > maxBytes {
                throw AppUpdateError.invalidRelease
            }
            completionHandler(.allow)
        } catch {
            lock.withLock { failure = error }
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let shouldCancel: Bool = lock.withLock {
            guard failure == nil else { return false }
            let next = totalReceived + Int64(data.count)
            guard next <= maxBytes else {
                failure = AppUpdateError.invalidRelease
                return true
            }
            do {
                try onChunk(data)
                totalReceived = next
                return false
            } catch {
                failure = error
                return true
            }
        }
        if shouldCancel { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let snapshot: (CheckedContinuation<Int64, Error>?, Error?, Int64) = lock.withLock {
            let cont = continuation
            continuation = nil
            return (cont, failure ?? error, totalReceived)
        }
        guard let cont = snapshot.0 else { return }
        if let err = snapshot.1 {
            cont.resume(throwing: err)
        } else {
            cont.resume(returning: snapshot.2)
        }
    }
}

/// Release metadata is untrusted input. The downloaded image and app must still
/// pass Developer ID, notarization, identity, and signed-version verification.
actor AppUpdateClient {
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 300
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration)
    }

    func releases() async throws -> [GitHubAppRelease] {
        var releases: [GitHubAppRelease] = []
        // Bound public API usage. Refuse a truncated catalog rather than silently
        // choosing by GitHub's creation dates, which do not reflect version order.
        for page in 1...5 {
            try Task.checkCancellation()
            let url = URL(string: "https://api.github.com/repos/\(AppUpdateConstants.repository)/releases?per_page=100&page=\(page)")!
            let data = try await fetch(url, limit: 8 * 1024 * 1024)
            let batch = try JSONDecoder().decode([GitHubAppRelease].self, from: data)
            releases += batch
            if batch.count < 100 { return releases }
        }
        throw AppUpdateError.unavailable
    }

    func check(current: AppReleaseVersion, channel: AppUpdateChannel, team: String) async throws -> AppUpdateOffer? {
        let releases = try await releases()
        let candidates = GitHubAppRelease.candidates(releases, newerThan: current, channel: channel)
        for release in candidates {
            try Task.checkCancellation()
            do {
                return try await offer(for: release, team: team)
            } catch AppUpdateError.incompatibleSystem {
                continue
            }
        }
        if !candidates.isEmpty { throw AppUpdateError.incompatibleSystem }
        return nil
    }

    func offer(for release: GitHubAppRelease, team: String) async throws -> AppUpdateOffer {
        guard let version = release.releaseVersion,
              let descriptor = release.asset(named: AppUpdateConstants.manifestAssetName),
              let image = release.asset(named: AppUpdateConstants.dmgFileName(for: version.description)),
              descriptor.size > 0, descriptor.size <= AppUpdateConstants.maxManifestBytes else {
            throw AppUpdateError.invalidRelease
        }
        let data = try await fetch(descriptor.browserDownloadURL, limit: Int(descriptor.size))
        guard data.count == descriptor.size else { throw AppUpdateError.invalidRelease }
        let manifest = try JSONDecoder().decode(AppUpdateManifest.self, from: data)
        try manifest.validate(version: version, team: team, size: image.size)
        guard let minimum = AppUpdateManifest.systemVersion(manifest.minimumSystemVersion),
              ProcessInfo.processInfo.isOperatingSystemAtLeast(minimum) else {
            throw AppUpdateError.incompatibleSystem
        }
        return AppUpdateOffer(manifest: manifest, downloadURL: image.browserDownloadURL)
    }

    func download(_ offer: AppUpdateOffer, to destination: URL,
                  onProgress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws {
        guard offer.downloadURL.absoluteString == AppUpdateConstants.assetDownloadURL(
            tag: "v\(offer.manifest.version)", fileName: offer.manifest.fileName
        ) else { throw AppUpdateError.invalidRelease }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw AppUpdateError.unavailable
        }
        let file = try FileHandle(forWritingTo: destination)
        defer { try? file.close() }
        let total = offer.manifest.size
        var written: Int64 = 0
        var lastReported: Int64 = 0
        let delegate = ChunkedUpdateDelegate(maxBytes: total, validateResponse: { try Self.validateResponse($0) }) { chunk in
            try file.write(contentsOf: chunk)
            written += Int64(chunk.count)
            if written - lastReported >= 256 * 1024 {
                lastReported = written
                onProgress?(written, total)
            }
        }
        let count = try await delegate.run(request: request(offer.downloadURL), in: session)
        guard count == total else { throw AppUpdateError.checksumMismatch }
        onProgress?(count, total)
    }

    func fetch(_ url: URL, limit: Int) async throws -> Data {
        guard Self.allowedURL(url) else { throw AppUpdateError.invalidRelease }
        var data = Data()
        let delegate = ChunkedUpdateDelegate(maxBytes: Int64(limit), validateResponse: { try Self.validateResponse($0) }) { chunk in
            data.append(chunk)
        }
        _ = try await delegate.run(request: request(url), in: session)
        return data
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Patter-Updater", forHTTPHeaderField: "User-Agent")
        if url.host == "api.github.com" {
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        return request
    }

    nonisolated static func allowedURL(_ url: URL) -> Bool {
        url.scheme == "https" && (url.port == nil || url.port == 443) && url.user == nil && url.password == nil
            && ["api.github.com", "github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
                .contains(url.host ?? "")
    }

    private nonisolated static func validateResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, let url = http.url, allowedURL(url) else {
            throw AppUpdateError.unavailable
        }
        if http.statusCode == 403 || http.statusCode == 429 { throw AppUpdateError.rateLimited }
        guard http.statusCode == 200 else { throw AppUpdateError.unavailable }
    }
}
