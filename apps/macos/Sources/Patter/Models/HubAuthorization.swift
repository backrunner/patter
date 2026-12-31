import CryptoKit
import Foundation

final class HubAuthorization: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct ActiveFetch {
        let limit: Int
        var buffer = Data()
        var failure: Error?
        let continuation: CheckedContinuation<Data, Error>
    }
    private let token: String
    private let lock = NSLock()
    private var loads: [Int: ActiveFetch] = [:]
    private var cancelledTasks = Set<Int>()
    init(_ token: String) { self.token = token.trimmingCharacters(in: .whitespacesAndNewlines) }

    func load(_ url: URL, in session: URLSession, limit: Int) async throws -> Data {
        let task = session.dataTask(with: authorize(URLRequest(url: url)))
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let shouldResume = lock.withLock { () -> Bool in
                    if cancelledTasks.remove(task.taskIdentifier) != nil || Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return false
                    }
                    loads[task.taskIdentifier] = ActiveFetch(limit: limit, continuation: continuation)
                    return true
                }
                if shouldResume { task.resume() } else { task.cancel() }
            }
        } onCancel: {
            lock.withLock {
                if loads[task.taskIdentifier] == nil {
                    cancelledTasks.insert(task.taskIdentifier)
                }
            }
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let allowed: Bool = lock.withLock {
            guard var entry = loads[dataTask.taskIdentifier] else { return false }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                entry.failure = PatterError(l("The Hugging Face repository is unavailable or requires authentication.", "无法访问该 Hugging Face 仓库，或仓库需要登录。"))
                loads[dataTask.taskIdentifier] = entry
                return false
            }
            if response.expectedContentLength > Int64(entry.limit) {
                entry.failure = PatterError(l("Model metadata is too large.", "模型元数据过大。"))
                loads[dataTask.taskIdentifier] = entry
                return false
            }
            if response.expectedContentLength > 0 {
                entry.buffer.reserveCapacity(Int(response.expectedContentLength))
                loads[dataTask.taskIdentifier] = entry
            }
            return true
        }
        completionHandler(allowed ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let exceeded: Bool = lock.withLock {
            guard var entry = loads[dataTask.taskIdentifier], entry.failure == nil else { return false }
            guard entry.buffer.count + data.count <= entry.limit else {
                entry.failure = PatterError(l("Model metadata is too large.", "模型元数据过大。"))
                loads[dataTask.taskIdentifier] = entry
                return true
            }
            entry.buffer.append(data)
            loads[dataTask.taskIdentifier] = entry
            return false
        }
        if exceeded { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let entry = lock.withLock({ loads.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let failure = entry.failure {
            entry.continuation.resume(throwing: failure)
        } else if let error {
            entry.continuation.resume(throwing: error)
        } else {
            entry.continuation.resume(returning: entry.buffer)
        }
    }

    func authorize(_ incoming: URLRequest) -> URLRequest {
        var request = incoming
        let url = request.url
        let permitted = url?.scheme == "https" && url?.host?.lowercased() == "huggingface.co" &&
            (url?.port == nil || url?.port == 443) && url?.user == nil && url?.password == nil
        let value = permitted && !token.isEmpty && !token.contains(where: \.isWhitespace) ? "Bearer " + token : nil
        request.setValue(value, forHTTPHeaderField: "Authorization")
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? authorize(request) : nil)
    }
}
