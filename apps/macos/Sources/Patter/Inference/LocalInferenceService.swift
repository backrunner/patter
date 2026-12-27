import CryptoKit
import Darwin
import Foundation
import Security

private struct LocalServiceRequest: Codable {
    var input: LocalInferenceInput
    let asr: URL, mt: URL?, draftMT: URL?, diarizer: URL?, vad: URL?, separator: URL?, separator3: URL?, voiceprint: URL?, ocr: URL?
    let original: Bool
}
private struct LocalServiceFrame: Codable {
    let owner: UUID?
    let request: LocalServiceRequest?
}

private enum LocalServiceSocket {
    static let flags = SecCSFlags(rawValue: 0)
    static let cdhashHex: String? = {
        var code: SecCode?, reference: SecStaticCode?, signing: CFDictionary?
        guard SecCodeCopySelf(flags, &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, flags, &reference) == errSecSuccess, let reference,
              SecCodeCopySigningInformation(reference, flags, &signing) == errSecSuccess,
              let hash = (signing as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else { return nil }
        return hash.map { String(format: "%02x", $0) }.joined()
    }()
    static let directory: String = {
        // Include `cdhashHex` so an in-place app update or dev rebuild immediately uses an isolated
        // socket without colliding with a warm daemon from the previous binary revision.
        let key = (Bundle.main.executableURL?.standardizedFileURL.path ?? "") + "|"
            + ModelLibrary.root.standardizedFileURL.path + "|"
            + (cdhashHex ?? "")
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "/private/tmp/patter-\(getuid())-\(digest)"
    }()
    static var path: String { directory + "/inference.sock" }
    static let requirement: SecRequirement? = {
        guard let hex = cdhashHex else { return nil }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, flags, &requirement) == errSecSuccess else { return nil }
        return requirement
    }()

    // Kernel-generated 32-byte `audit_token_t` embeds `pidversion`, which XNU increments on every
    // process incarnation and cannot be forged by user space. Caching verified tokens avoids
    // 6-25 ms of repeated Security.framework Mach/disk IPC on every 360 ms live draft.
    private static let authCacheLock = NSLock()
    private static var verifiedTokens: [Data: String] = [:]

    static func checkDirectory() throws {
        if mkdir(directory, 0o700) != 0 && errno != EEXIST { throw posix() }
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_uid == getuid(), (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_mode & 0o777 == 0o700 else { throw POSIXError(.EACCES) }
    }
    static func posix() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    static func make() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posix() }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout.size(ofValue: noSigPipe)))
        return fd
    }
    static func address<T>(_ operation: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { bytes in bytes.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { operation($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
    /// The audit token binds Security.framework's check to this connection's
    /// peer even if that process exits and its PID is subsequently reused.
    static func authenticate(_ fd: Int32) throws -> String {
        var uid: uid_t = 0, gid: gid_t = 0, token = audit_token_t()
        var length = socklen_t(MemoryLayout.size(ofValue: token))
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0,
              length == MemoryLayout.size(ofValue: token), let requirement else { throw POSIXError(.EACCES) }
        let data = withUnsafeBytes(of: token) { Data($0) }
        if let cached = authCacheLock.withLock({ verifiedTokens[data] }) {
            return cached
        }
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit as String: data] as CFDictionary, flags, &guest) == errSecSuccess,
              let guest, SecCodeCheckValidity(guest, flags, requirement) == errSecSuccess else { throw POSIXError(.EACCES) }
        let peerID = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        authCacheLock.withLock {
            if verifiedTokens.count >= 64 { verifiedTokens.removeAll(keepingCapacity: true) }
            verifiedTokens[data] = peerID
        }
        return peerID
    }
    static func send<T: Encodable>(_ value: T, fd: Int32) throws {
        try LengthPrefixedJSON.write(try JSONEncoder().encode(value), to: fd, limit: 2 << 20)
    }
}

private final class LocalServiceCall: @unchecked Sendable {
    let owner: UUID?
    private let lock = NSLock()
    private var descriptor: Int32?
    private var cancelled = false
    init(_ owner: UUID?) { self.owner = owner }
    func checkCancellation() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
    func connect() throws -> Int32 {
        try LocalServiceSocket.checkDirectory()
        for attempt in 0..<135 {
            try checkCancellation()
            let fd = try LocalServiceSocket.make()
            if LocalServiceSocket.address({ Darwin.connect(fd, $0, $1) }) == 0 {
                do {
                    _ = try LocalServiceSocket.authenticate(fd)
                    var readTimeout = timeval(tv_sec: 135, tv_usec: 0), writeTimeout = timeval(tv_sec: 8, tv_usec: 0)
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &readTimeout, socklen_t(MemoryLayout.size(ofValue: readTimeout)))
                    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &writeTimeout, socklen_t(MemoryLayout.size(ofValue: writeTimeout)))
                    try lock.withLock {
                        guard !cancelled else { throw CancellationError() }
                        descriptor = fd
                    }
                    return fd
                } catch { Darwin.close(fd); throw error }
            }
            let error = LocalServiceSocket.posix()
            Darwin.close(fd)
            guard error.code == .ENOENT || error.code == .ECONNREFUSED else { throw error }
            if attempt == 0 || attempt == 80 {
                let child = Process()
                child.executableURL = Bundle.main.executableURL
                child.arguments = ["--local-inference-service"]
                child.standardInput = FileHandle.nullDevice; child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
                try child.run()
            }
            // Fast micro-backoff (2 ms -> 5 ms -> 15 ms -> 40 ms) connects as soon as the daemon binds
            // (~4–8 ms) instead of burning 40–80 ms on a fixed polling interval, while keeping a ~4 s budget.
            let pause: TimeInterval
            if attempt < 10 { pause = 0.002 }
            else if attempt < 25 { pause = 0.005 }
            else if attempt < 50 { pause = 0.015 }
            else { pause = 0.04 }
            Thread.sleep(forTimeInterval: pause)
        }
        throw PatterError(l("The local inference service did not start.", "本机推理服务未能启动。"))
    }
    func cancel() {
        lock.withLock {
            cancelled = true
            if let descriptor { Darwin.shutdown(descriptor, SHUT_RDWR) }
        }
    }
    var connected: Bool {
        lock.withLock {
            guard let descriptor else { return false }
            var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            return poll(&event, 1, 0) == 0
        }
    }
    func close() {
        lock.withLock {
            if let descriptor { Darwin.close(descriptor); self.descriptor = nil }
        }
    }
}

/// A source keeps this connection across segments. EOF distinguishes a source
/// that stopped or crashed from one that is waiting through a pause in speech.
private final class LocalSourceLease: @unchecked Sendable {
    private let call: LocalServiceCall
    private let setup = NSLock()
    let id: UUID
    init(_ id: UUID) { self.id = id; call = LocalServiceCall(id) }
    func ensure() throws {
        try setup.withLock {
            try call.checkCancellation()
            if call.connected { return }
            call.close()
            let fd = try call.connect()
            do {
                try LocalServiceSocket.send(LocalServiceFrame(owner: id, request: nil), fd: fd)
                guard let data = try LengthPrefixedJSON.read(from: fd, limit: 4096),
                      try JSONDecoder().decode(InferenceResult.self, from: data).stage == "leased" else { throw POSIXError(.ENOTCONN) }
            } catch { call.close(); throw error }
        }
    }
    func invalidate() {
        setup.withLock { call.close() }
    }
    func release() {
        call.cancel()
        setup.withLock { call.close() }
    }
}

final class SharedInferenceClient: @unchecked Sendable {
    static let worker = Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker")
    static var isPackagedClient: Bool {
        ["app.patter.mac", "app.patter.mac.dev"].contains(Bundle.main.bundleIdentifier ?? "")
            && !["--benchmark-files","--replay","--local-inference-service"].contains(CommandLine.arguments.dropFirst().first ?? "")
    }
    private let lock = NSLock()
    private var calls: [UUID: LocalServiceCall] = [:]
    private var leases: [UUID: LocalSourceLease] = [:]
    func cancel(owner: UUID?) {
        let affected = lock.withLock {
            let jobs = calls.values.filter { owner == nil || $0.owner == owner }
            let ending: [LocalSourceLease]
            if let owner { ending = leases.removeValue(forKey: owner).map { [$0] } ?? [] }
            else { ending = Array(leases.values); leases.removeAll() }
            return (jobs, ending)
        }
        for call in affected.0 { call.cancel() }
        for lease in affected.1 { lease.release() }
    }

    /// Asks a running local daemon to unload any idle worker (releasing `ModelFolderLeases` and RAM)
    /// without ever spawning a new daemon if none is running.
    @discardableResult
    func unloadIdleIfConnected() -> Bool {
        guard let fd = try? LocalServiceSocket.make() else { return false }
        defer { Darwin.close(fd) }
        guard LocalServiceSocket.address({ Darwin.connect(fd, $0, $1) }) == 0 else { return false }
        guard (try? LocalServiceSocket.authenticate(fd)) != nil else { return false }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        let dummy = ModelLibrary.root.appending(path: "asr", directoryHint: .isDirectory)
        let req = LocalServiceRequest(
            input: LocalInferenceInput(control: "unload_idle"),
            asr: dummy, mt: nil, draftMT: nil, diarizer: nil, vad: nil,
            separator: nil, separator3: nil, voiceprint: nil, ocr: nil, original: false
        )
        guard (try? LocalServiceSocket.send(LocalServiceFrame(owner: nil, request: req), fd: fd)) != nil,
              let data = try? LengthPrefixedJSON.read(from: fd, limit: 4096),
              let reply = try? JSONDecoder().decode(InferenceResult.self, from: data) else {
            return false
        }
        return reply.stage == "unloaded"
    }
    func perform(_ input: LocalInferenceInput, owner: UUID?, setup: LocalModelSetup,
                 original: ((InferenceResult) -> Void)?) async throws -> InferenceResult {
        let id = UUID(), call = LocalServiceCall(owner)
        let lease: LocalSourceLease? = try lock.withLock {
            try Task.checkCancellation()
            guard calls.count < 32 else { throw PatterError(l("Local inference queue is full.", "本地推理队列已满。")) }
            calls[id] = call
            guard let owner else { return nil }
            if let existing = leases[owner] { return existing }
            let created = LocalSourceLease(owner); leases[owner] = created; return created
        }
        defer { _ = lock.withLock { calls.removeValue(forKey: id) } }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let result = Result<InferenceResult, Error> {
                        let request = LocalServiceRequest(input: input, asr: setup.asr, mt: setup.mt, draftMT: setup.draftMT,
                                                          diarizer: setup.diarizer,
                                                          vad: setup.vad, separator: setup.separator,
                                                          separator3: setup.separator3, voiceprint: setup.voiceprint, ocr: setup.ocr,
                                                          original: original != nil)
                        let frame = LocalServiceFrame(owner: owner, request: request)
                        for attempt in 0..<2 {
                            try call.checkCancellation()
                            try lease?.ensure()
                            let fd = try call.connect()
                            var sawReply = false
                            do {
                                defer { call.close() }
                                try LocalServiceSocket.send(frame, fd: fd)
                                while let data = try LengthPrefixedJSON.read(from: fd, limit: 1 << 20) {
                                    sawReply = true
                                    try call.checkCancellation()
                                    let reply = try JSONDecoder().decode(InferenceResult.self, from: data)
                                    if let issue = reply.error { throw PatterError(issue) }
                                    if reply.stage == "asr_partial" || reply.stage == "original" || reply.stage == "partial" {
                                        original?(reply)
                                    } else {
                                        return reply
                                    }
                                }
                            } catch {
                                try call.checkCancellation()
                                if attempt == 0 && !sawReply {
                                    lease?.invalidate()
                                    continue
                                }
                                throw error
                            }
                            try call.checkCancellation()
                            if attempt == 0 && !sawReply {
                                lease?.invalidate()
                                continue
                            }
                            break
                        }
                        throw PatterError(l("The local inference service disconnected.", "本机推理服务已断开。"))
                    }
                    continuation.resume(with: result)
                }
            }
        } onCancel: { call.cancel() }
    }
}

final class LocalInferenceService: @unchecked Sendable {
    private let pool = LocalInferencePool()
    private let lock = NSLock()
    private var connections = 0
    private var owners = [String: UUID]()
    private var ownerMonitors = [String: DispatchSourceRead]()
    private var lastWork = DispatchTime.now().uptimeNanoseconds
    static func run() { try? LocalInferenceService().serve() }

    private func serve() throws {
        try LocalServiceSocket.checkDirectory()
        let election = Darwin.open(LocalServiceSocket.directory + "/service.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard election >= 0 else { throw LocalServiceSocket.posix() }
        defer { Darwin.close(election) }
        guard flock(election, LOCK_EX | LOCK_NB) == 0 else { return }
        let listener = try LocalServiceSocket.make()
        defer { Darwin.close(listener); unlink(LocalServiceSocket.path); pool.shutdown() }
        unlink(LocalServiceSocket.path)
        guard LocalServiceSocket.address({ Darwin.bind(listener, $0, $1) }) == 0,
              chmod(LocalServiceSocket.path, 0o600) == 0, listen(listener, 32) == 0 else { throw LocalServiceSocket.posix() }
        let executablePath = Bundle.main.executableURL?.path
        var startupStat = stat()
        let hasStartupStat = executablePath.map { stat($0, &startupStat) == 0 } ?? false
        while true {
            var event = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 250)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw LocalServiceSocket.posix() }
            if ready == 0 {
                // Exit promptly if the app bundle on disk was updated/replaced while idle, or after
                // the 15.5-minute unwired translation retention window expires.
                let binarySuperseded: Bool = {
                    guard hasStartupStat, let executablePath else { return false }
                    var cur = stat()
                    guard stat(executablePath, &cur) == 0 else { return true }
                    return cur.st_dev != startupStat.st_dev || cur.st_ino != startupStat.st_ino
                }()
                let shouldExit = lock.withLock {
                    connections == 0 && owners.isEmpty
                        && (binarySuperseded || DispatchTime.now().uptimeNanoseconds - lastWork > 930_000_000_000)
                }
                if shouldExit {
                    // Unlink first so incoming clients launch a successor, then drain any
                    // client that connected into our backlog just before unlink.
                    unlink(LocalServiceSocket.path)
                    var check = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                    if poll(&check, 1, 0) <= 0 { return }
                } else {
                    continue
                }
            }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { continue }
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout.size(ofValue: noSigPipe)))
            let allowed = lock.withLock {
                guard connections < 64 else { return false }
                connections += 1; return true
            }
            if !allowed { Darwin.close(fd); continue }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                if !handle(fd) { finishedConnection(fd) }
            }
        }
    }
    private func finishedConnection(_ fd: Int32) {
        Darwin.close(fd)
        lock.withLock { connections -= 1; lastWork = DispatchTime.now().uptimeNanoseconds }
    }
    /// An owner socket transfers to a dispatch read source; all other requests
    /// release their descriptor as soon as the bounded operation returns.
    private func handle(_ fd: Int32) -> Bool {
        do {
            let peer = try LocalServiceSocket.authenticate(fd)
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            guard let data = try LengthPrefixedJSON.read(from: fd, limit: 2 << 20) else { return false }
            let frame = try JSONDecoder().decode(LocalServiceFrame.self, from: data)
            let key = frame.owner.map { peer + "-" + $0.uuidString }
            guard let request = frame.request else {
                guard let key else { throw POSIXError(.EINVAL) }
                try holdSource(key, fd: fd)
                return true
            }
            if request.input.control == "unload_idle" {
                let unloaded = pool.unloadIfIdle()
                try LocalServiceSocket.send(InferenceResult(id: "", stage: unloaded ? "unloaded" : "busy"), fd: fd)
                return false
            }
            let owner = try key.map { key in
                guard let owner = lock.withLock({ owners[key] }) else { throw POSIXError(.ENOTCONN) }
                return owner
            }
            let modelRoot = ModelLibrary.root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
            let urls = [request.asr, request.mt, request.draftMT, request.diarizer, request.vad, request.separator, request.separator3, request.voiceprint, request.ocr].compactMap { $0 }
            guard urls.allSatisfy({ $0.isFileURL && $0.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(modelRoot) }) else {
                throw PatterError(l("Choose models from the Patter library.", "请从 Patter 模型库选取模型。"))
            }
            let setup = LocalModelSetup(asr: request.asr, mt: request.mt, diarizer: request.diarizer,
                                        executable: SharedInferenceClient.worker, draftMT: request.draftMT, vad: request.vad,
                                        separator: request.separator, separator3: request.separator3, voiceprint: request.voiceprint, ocr: request.ocr)
            var input = request.input
            if let scope = input.sourceID { input.sourceID = peer + "-" + scope }
            if let scope = input.cacheScope { input.cacheScope = peer + "-" + scope }
            let finished = DispatchSemaphore(value: 0)
            let task = Task {
                defer { finished.signal() }
                do {
                    let sendOriginal: ((InferenceResult) -> Void)? = request.original ? { response in
                        try? LocalServiceSocket.send(response, fd: fd)
                    } : nil
                    let result = try await pool.perform(input, owner: owner, setup: setup, requiresLiveOwner: true, original: sendOriginal)
                    try LocalServiceSocket.send(result, fd: fd)
                } catch { try? LocalServiceSocket.send(InferenceResult(id: "", error: error.localizedDescription), fd: fd) }
            }
            let deadline = DispatchTime.now().uptimeNanoseconds + 120_000_000_000
            while finished.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
                var connection = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                if poll(&connection, 1, 0) > 0 || DispatchTime.now().uptimeNanoseconds > deadline {
                    task.cancel()
                    Darwin.shutdown(fd, SHUT_RDWR)
                    finished.wait()
                    break
                }
            }
        } catch let error as POSIXError where error.code == .ENOTCONN {
            // Close without writing an error frame so SharedInferenceClient sees sawReply == false,
            // invalidates its stale LocalSourceLease, and transparently reconnects on attempt == 1.
        } catch { try? LocalServiceSocket.send(InferenceResult(id: "", error: error.localizedDescription), fd: fd) }
        return false
    }
    private func holdSource(_ key: String, fd: Int32) throws {
        let owner = UUID()
        let staleMonitor: DispatchSourceRead? = lock.withLock {
            let stale = ownerMonitors.removeValue(forKey: key)
            pool.retain(owner: owner)
            owners[key] = owner
            return stale
        }
        staleMonitor?.cancel()
        do { try LocalServiceSocket.send(InferenceResult(id: "", stage: "leased"), fd: fd) }
        catch {
            lock.withLock {
                if owners[key] == owner { owners.removeValue(forKey: key) }
            }
            pool.release(owner: owner)
            throw error
        }
        let monitor = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
        monitor.setEventHandler { [self] in
            let current: DispatchSourceRead? = lock.withLock {
                if owners[key] == owner {
                    owners.removeValue(forKey: key)
                    return ownerMonitors.removeValue(forKey: key)
                }
                return nil
            }
            (current ?? monitor).cancel()
        }
        monitor.setCancelHandler { [self] in pool.release(owner: owner); finishedConnection(fd) }
        lock.withLock { ownerMonitors[key] = monitor }
        monitor.resume()
    }
}
