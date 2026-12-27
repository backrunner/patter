import Foundation

/// Worker arguments identify a compatible warm process. Weights load on demand.
struct LocalModelSetup: Equatable {
    let asr: URL
    let mt: URL?
    let diarizer: URL?
    let executable: URL
    var draftMT: URL? = nil
    var vad: URL? = nil
    var separator: URL? = nil
    var separator3: URL? = nil
    var voiceprint: URL? = nil
    var ocr: URL? = nil

    /// The model's folder name, as usage history shows it.
    var translationName: String { mt?.lastPathComponent ?? "" }

    static var selected: Self {
        let primaryMT = ModelLibrary.selectedURL(for: "mt")
        return Self(asr: ModelLibrary.selectedURL(for: "asr"), mt: primaryMT,
             diarizer: ModelLibrary.selectedDiarizer(),
             executable: Bundle.main.bundleURL.appending(path: "Contents/Helpers/patter-mlx-worker"),
             draftMT: ModelLibrary.selectedDraftMT(primaryMT: primaryMT),
             vad: ModelLibrary.selectedVAD(), separator: ModelLibrary.selectedSeparator(),
             separator3: ModelLibrary.selectedSeparator3(), voiceprint: ModelLibrary.selectedVoiceprint(),
             ocr: ModelLibrary.selectedOCR())
    }
}

/// The packaged clients delegate to one per-user service. Direct workers remain
/// available for the service itself and isolated benchmark/test executables.
/// Live captions lead queued document text, with periodic text service.
/// Mutable scheduling state and tickets are confined to the serial queue.
final class LocalInferencePool: @unchecked Sendable {
    static let shared = LocalInferencePool(useService: SharedInferenceClient.isPackagedClient)
    typealias Reply = Result<InferenceResult, Error>
    typealias Operation = (InferenceWorker, @escaping (Reply) -> Void) -> Void

    private final class Ticket: @unchecked Sendable {
        var cancelled = false
        private var continuation: CheckedContinuation<InferenceResult, Error>?

        func bind(_ continuation: CheckedContinuation<InferenceResult, Error>) {
            self.continuation = continuation
        }

        func resume(with result: Reply) {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(with: result)
        }
    }

    private struct Job {
        let ticket: Ticket
        let owner: UUID?
        let kind: Schedule.Kind
        let setup: LocalModelSetup
        let operation: Operation
    }

    private let queue = DispatchQueue(label: "app.patter.local-model-scheduler", qos: .userInitiated)
    private var pending = [Job]()
    private var active: Job?
    private var worker: InferenceWorker?
    private var configuration: LocalModelSetup?
    private var owners = Set<UUID>()
    private var schedule = Schedule()

    // A final can arrive while other tracks' drafts are already waiting for the GPU.
    // Bound both priorities so sustained speech cannot starve previews or document text.
    struct Schedule {
        enum Kind { case final, draft, document }
        private var captionBurst = 0
        private var finalBurst = 0

        mutating func next(_ queue: [Kind]) -> Int {
            let index: Int
            if captionBurst >= 4, let document = queue.firstIndex(of: .document) {
                index = document
            } else if finalBurst >= 4, let draft = queue.firstIndex(of: .draft) {
                index = draft
            } else {
                index = queue.firstIndex(of: .final) ?? queue.firstIndex(of: .draft) ?? 0
            }
            switch queue[index] {
            case .document: captionBurst = 0
            case .draft: captionBurst = min(4, captionBurst + 1); finalBurst = 0
            case .final: captionBurst = min(4, captionBurst + 1); finalBurst = min(4, finalBurst + 1)
            }
            return index
        }
    }
    private var remainingUse = UUID()
    private var unloadAfterRequest = false
    private var unloadWhenDrained = false
    private var pressure: DispatchSourceMemoryPressure?
    private let service: SharedInferenceClient?
    private var prewarmLock = NSLock()
    private var clientPrewarmInFlight = false
    private var lastPrewarmKey: String?
    private var lastPrewarmUptimeNS: UInt64 = 0
    private static let idleTrimDelay: DispatchTimeInterval = .seconds(30)
    private static let idleUnloadDelay: DispatchTimeInterval = .seconds(900)

    init(useService: Bool = false) {
        service = useService ? SharedInferenceClient() : nil
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if self.pressure?.data.contains(.critical) == true || self.owners.isEmpty {
                self.releaseForPressure()
            } else if self.active == nil, let worker = self.worker {
                worker.reclaim()
            }
        }
        source.resume()
        pressure = source
    }

    func perform(_ input: LocalInferenceInput, owner: UUID?, setup: LocalModelSetup, requiresLiveOwner: Bool = false,
                 original: ((InferenceResult) -> Void)? = nil) async throws -> InferenceResult {
        if let service, setup.executable.standardizedFileURL == SharedInferenceClient.worker.standardizedFileURL {
            return try await service.perform(input, owner: owner, setup: setup, original: original)
        }
        if input.control == "prewarm" {
            return try await performPrewarmOnQueue(input, setup: setup)
        }
        return try await run(owner: owner, setup: setup, requiresLiveOwner: requiresLiveOwner,
                             isDraft: input.isDraft == true) { worker, done in
            worker.submit(input, original: original, completion: done)
        }
    }

    /// Asynchronously wakes the local worker, fuses translation weights, compiles Metal pipelines,
    /// and pre-populates the target language's prompt prefix KV cache before user text arrives.
    /// Completely non-blocking, deduplicated, and yields immediately if real work is active.
    func prewarm(setup: LocalModelSetup = .selected, targetLanguage: String? = nil) {
        guard let mt = setup.mt,
              FileManager.default.isExecutableFile(atPath: setup.executable.path),
              ModelLibrary.hasWeights(in: mt) else { return }
        let normalizedTarget = targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = mt.standardizedFileURL.path + "|" + normalizedTarget
        let now = DispatchTime.now().uptimeNanoseconds

        if service != nil, setup.executable.standardizedFileURL == SharedInferenceClient.worker.standardizedFileURL {
            let shouldDispatch = prewarmLock.withLock { () -> Bool in
                if clientPrewarmInFlight { return false }
                if lastPrewarmKey == key && now &- lastPrewarmUptimeNS < 120_000_000_000 { return false }
                clientPrewarmInFlight = true
                return true
            }
            guard shouldDispatch else { return }
            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                let succeeded: Bool
                do {
                    _ = try await self.perform(
                        LocalInferenceInput(control: "prewarm", targetLanguage: normalizedTarget.isEmpty ? nil : normalizedTarget),
                        owner: nil,
                        setup: setup
                    )
                    succeeded = true
                } catch {
                    succeeded = false
                }
                self.prewarmLock.withLock {
                    self.clientPrewarmInFlight = false
                    if succeeded {
                        self.lastPrewarmKey = key
                        self.lastPrewarmUptimeNS = DispatchTime.now().uptimeNanoseconds
                    }
                }
            }
            return
        }

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            _ = try? await self.performPrewarmOnQueue(
                LocalInferenceInput(control: "prewarm", targetLanguage: normalizedTarget.isEmpty ? nil : normalizedTarget),
                setup: setup
            )
        }
    }

    private func performPrewarmOnQueue(_ input: LocalInferenceInput, setup: LocalModelSetup) async throws -> InferenceResult {
        guard let mt = setup.mt else { return InferenceResult(id: "", stage: "prewarmed") }
        let normalizedTarget = input.targetLanguage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = mt.standardizedFileURL.path + "|" + normalizedTarget
        let ticket = Ticket()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    ticket.bind(continuation)
                    guard !ticket.cancelled else { ticket.resume(with: .failure(CancellationError())); return }
                    let now = DispatchTime.now().uptimeNanoseconds
                    // Never queue behind or delay real inference, and skip if already warm for this target.
                    if active != nil || !pending.isEmpty {
                        ticket.resume(with: .success(InferenceResult(id: "", stage: "prewarmed")))
                        return
                    }
                    if worker != nil, configuration == setup,
                       lastPrewarmKey == key, now &- lastPrewarmUptimeNS < 600_000_000_000 {
                        ticket.resume(with: .success(InferenceResult(id: "", stage: "prewarmed")))
                        return
                    }
                    lastPrewarmKey = key
                    lastPrewarmUptimeNS = now
                    pending.append(Job(ticket: ticket, owner: nil, kind: .document, setup: setup) { worker, done in
                        worker.prewarm(targetLanguage: normalizedTarget.isEmpty ? nil : normalizedTarget, completion: done)
                    })
                    pump()
                }
            }
        } onCancel: {
            self.queue.async { self.cancel(ticket) }
        }
    }

    func run(owner: UUID?, setup: LocalModelSetup, requiresLiveOwner: Bool = false,
             isDraft: Bool = false, operation: @escaping Operation) async throws -> InferenceResult {
        let ticket = Ticket()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    ticket.bind(continuation)
                    guard !ticket.cancelled else { ticket.resume(with: .failure(CancellationError())); return }
                    if requiresLiveOwner, let owner, !owners.contains(owner) {
                        ticket.resume(with: .failure(CancellationError())); return
                    }
                    guard pending.count < 32 else {
                        ticket.resume(with: .failure(PatterError(l("Local inference queue is full.", "本地推理队列已满。"))))
                        return
                    }
                    if let owner { owners.insert(owner); unloadWhenDrained = false }
                    let kind: Schedule.Kind = owner == nil ? .document : (isDraft ? .draft : .final)
                    pending.append(Job(ticket: ticket, owner: owner, kind: kind, setup: setup,
                                       operation: operation))
                    pump()
                }
            }
        } onCancel: {
            self.queue.async { self.cancel(ticket) }
        }
    }

    private func pump() {
        guard active == nil else { return }
        guard !pending.isEmpty else {
            if unloadWhenDrained { unloadWhenDrained = false; unload(); return }
            let token = UUID()
            remainingUse = token
            // Stage 1 (30 s): trim transient Metal recycle buffers & extra KV cache slots while keeping
            // unwired translation weights and primary prefix KV hot in unified memory.
            queue.asyncAfter(deadline: .now() + Self.idleTrimDelay) { [weak self] in
                guard let self, self.remainingUse == token, self.active == nil, self.pending.isEmpty else { return }
                self.worker?.reclaim()
            }
            // Stage 2 (15 min): fully terminate an idle text worker if no live sources hold it.
            queue.asyncAfter(deadline: .now() + Self.idleUnloadDelay) { [weak self] in
                guard let self, self.remainingUse == token, self.active == nil,
                      self.pending.isEmpty, self.owners.isEmpty else { return }
                self.unload()
            }
            return
        }
        remainingUse = UUID()
        let index = schedule.next(pending.map(\.kind))
        let job = pending.remove(at: index)
        if worker != nil && configuration != job.setup { unload() }
        active = job
        do {
            if worker == nil {
                worker = try InferenceWorker(asr: job.setup.asr, mt: job.setup.mt, draftMT: job.setup.draftMT,
                                             diarizer: job.setup.diarizer,
                                             vad: job.setup.vad, separator: job.setup.separator,
                                             separator3: job.setup.separator3, voiceprint: job.setup.voiceprint,
                                             ocr: job.setup.ocr,
                                             executable: job.setup.executable)
                configuration = job.setup
            }
            job.operation(worker!) { reply in self.queue.async { self.finish(job, reply) } }
        } catch { finish(job, .failure(error)) }
    }

    private func finish(_ job: Job, _ reply: Reply) {
        guard active?.ticket === job.ticket else {
            job.ticket.resume(with: job.ticket.cancelled ? .failure(CancellationError()) : reply)
            return
        }
        active = nil
        let result: Reply = job.ticket.cancelled ? .failure(CancellationError()) : reply
        // A healthy reply discarded for a stopped source can leave the shared
        // worker warm for the remaining sources.
        if case .failure = reply { unload() }
        if unloadAfterRequest { unloadAfterRequest = false; unload() }
        job.ticket.resume(with: result)
        pump()
    }

    private func abortActiveAndUnload() {
        let current = active
        active = nil
        unload()
        if let current {
            current.ticket.cancelled = true
            current.ticket.resume(with: .failure(CancellationError()))
        }
        pump()
    }

    private func cancel(_ ticket: Ticket) {
        let alreadyCancelled = ticket.cancelled
        ticket.cancelled = true
        if let job = active, job.ticket === ticket {
            guard owners.contains(where: { $0 != job.owner }) else { abortActiveAndUnload(); return }
            // The pipe is serial. Let a short in-flight decode drain instead of
            // forcing every other live source to reload ASR and MT from scratch.
            guard !alreadyCancelled else { return }
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.active?.ticket === ticket else { return }
                self.abortActiveAndUnload()
            }
        } else if let index = pending.firstIndex(where: { $0.ticket === ticket }) {
            pending.remove(at: index).ticket.resume(with: .failure(CancellationError()))
        }
    }

    func retain(owner: UUID) {
        queue.sync { owners.insert(owner); unloadWhenDrained = false }
    }
    func release(owner: UUID) {
        service?.cancel(owner: owner)
        queue.sync {
            // A service-side caption job may finish after its socket closes.
            let present = owners.remove(owner) != nil
            for job in pending.filter({ $0.owner == owner }) { cancel(job.ticket) }
            if let job = active, job.owner == owner || (owners.isEmpty && job.ticket.cancelled) {
                cancel(job.ticket)
            }
            if present && owners.isEmpty {
                if active == nil && pending.isEmpty { unload() } else { unloadWhenDrained = true }
            }
        }
    }

    /// An active bounded request may finish before relinquishing its weights.
    private func releaseForPressure() {
        if active == nil { unload() } else { unloadAfterRequest = true }
    }
    func reclaimMemory() {
        if let service {
            Task.detached(priority: .utility) { _ = service.unloadIdleIfConnected() }
        }
        queue.sync { releaseForPressure() }
    }

    /// Synchronously unloads any idle warm worker (releasing `ModelFolderLeases` so model folders can
    /// be deleted or replaced in Settings) while leaving active caption/translation sessions untouched.
    @discardableResult
    func unloadIfIdle() -> Bool {
        let serviceUnloaded = service?.unloadIdleIfConnected() ?? false
        let localUnloaded = queue.sync { () -> Bool in
            guard active == nil, pending.isEmpty, owners.isEmpty else { return false }
            let hadWorker = (worker != nil)
            unload()
            return hadWorker
        }
        return serviceUnloaded || localUnloaded
    }

    func shutdown() {
        service?.cancel(owner: nil)
        queue.sync {
            owners.removeAll()
            for job in pending {
                job.ticket.cancelled = true
                job.ticket.resume(with: .failure(CancellationError()))
            }
            pending.removeAll()
            if active != nil { abortActiveAndUnload() } else { unload() }
        }
    }
    private func unload() {
        worker?.stop()
        worker = nil
        configuration = nil
        lastPrewarmKey = nil
        lastPrewarmUptimeNS = 0
        prewarmLock.withLock {
            lastPrewarmKey = nil
            lastPrewarmUptimeNS = 0
        }
    }
}
