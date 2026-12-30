import AppKit
import Foundation
import Darwin

struct BrowserMessage: Decodable {
    let id: String
    let type: String
    let tab: Int
    let session: String
    let target: String?
    let text: String?
    let imageBase64: String?
    let texts: [String]?
    let pcm16Base64: String?
    let name: String?
    let endTimeMs: UInt64?
    let shortcuts: [String: String]?
}

@MainActor
final class BrowserNativeHost {
    @MainActor private struct Session {
        let document = BrowserDocumentTranslationCache()
        let tab: Int, target: String, name: String
        let epoch = UInt64.random(in: 1...UInt64(Int64.max))
        var nextSegment: UInt64 = 0
        var lease: BrowserCaptureLease?
        var captureStart: UInt64?
        var runner: RoutedInferenceWorker?
    }
    private struct AudioPosition {
        var key: Caption.ID
        var start: UInt64, end: UInt64
        var sentOriginal = false
    }
    private let archive = TranscriptArchive()
    private let archiveSession = UUID(), archiveDate = Date()
    private var position: AudioPosition?
    private var sessions: [String:Session] = [:]
    private var jobs: [BrowserMessage] = []
    private var busy: BrowserMessage?
    private var connection: BrowserCaptureLease?
    /// Text runs beside audio. The shared worker already puts captions ahead of documents, and an
    /// endpoint limits its own parallel requests, so a page never waits for a pause in speech.
    @MainActor private struct TextWork { let request: BrowserMessage; let started: Date; let task: Task<Void,Never> }
    private var textWork: [String:TextWork] = [:]
    private var lastWork = Date()
    private var exiting = false

    static func runIfRequested(_ arguments: [String]) -> Bool {
        guard let origin = arguments.first, origin.hasPrefix("chrome-extension://") else { return false }
        guard origin == BrowserIntegration.origin, BrowserIntegration.enabled else { return true }
        let bridge = BrowserNativeHost()
        bridge.run()
        return true
    }

    private var permitted: Bool {
        UserDefaults.standard.synchronize()
        let blocked = UserDefaults.standard.stringArray(forKey: "excludedSources") ?? []
        return BrowserIntegration.enabled && !blocked.contains { $0 == "com.google.Chrome" || $0.hasPrefix("com.google.Chrome.") }
    }
    private func revoke() {
        textWork.values.forEach { $0.task.cancel() }
        sessions.values.forEach { $0.document.clear() }
        reply(["event":"revoked"])
        exiting = true
    }
    private func run() {
        connection = try? BrowserCaptureLease.session()
        guard connection != nil else { return }
        BrowserIntegration.announceActivity()
        UsageLedger.shared.start()
        let workspace = NSWorkspace.shared.notificationCenter
        let sleep = workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.revoke() }
        }
        let lock = DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.revoke() }
        }
        let stop = DistributedNotificationCenter.default().addObserver(forName: BrowserIntegration.stopNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.revoke() }
        }
        defer {
            workspace.removeObserver(sleep); DistributedNotificationCenter.default().removeObserver(lock)
            DistributedNotificationCenter.default().removeObserver(stop)
            textWork.values.forEach { $0.task.cancel() }
            for session in sessions.values { session.document.clear(); session.runner?.stop() }
            sessions.removeAll()
            archive.drain()
            UsageLedger.shared.drain()
            connection = nil
            BrowserIntegration.announceActivity()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                while let frame = try LengthPrefixedJSON.read(from: STDIN_FILENO) {
                    let message = try JSONDecoder().decode(BrowserMessage.self, from: frame)
                    DispatchQueue.main.sync { MainActor.assumeIsolated { self?.receive(message) } }
                }
            } catch { /* A malformed or truncated frame closes its own connection. */ }
            DispatchQueue.main.async { self?.exiting = true }
        }
        var lastCheck = Date.distantPast
        while !exiting {
            CFRunLoopRunInMode(.defaultMode, 0.15, false)
            if Date().timeIntervalSince(lastCheck) >= 1 {
                if !permitted { revoke() }
                if let current = busy, Date().timeIntervalSince(lastWork) > 118 {
                    stopRunner(current.session)
                    finish(current, ["error":l("Inference timed out", "推理超时")])
                }
                for work in textWork.values where Date().timeIntervalSince(work.started) > 118 {
                    work.task.cancel()
                    finishText(work.request, ["error":l("Inference timed out", "推理超时")])
                }
                lastCheck = Date()
            }
        }
    }
    private func reply(_ row: [String:Any]) {
        do { try LengthPrefixedJSON.write(row,to: STDOUT_FILENO) } catch { exiting = true }
    }
    private func receive(_ m: BrowserMessage) {
        guard !exiting else { return }
        guard m.id.utf8.count <= 80, m.tab >= 0, UUID(uuidString:m.session) != nil else { exiting = true; return }
        do {
            guard permitted else { revoke(); return }
            BrowserShortcuts.record(m.shortcuts)
            if m.type == "info" {
                TextTranslationService.prewarm(source: "com.google.Chrome", target: m.target)
                var row = Self.engine(); row["id"] = m.id
                reply(row); return
            }
            if m.type == "selection" || m.type == "image" {
                guard let target = m.target, !target.isEmpty, target.utf8.count <= 64 else { throw PatterError("Invalid target") }
                try translateText(m) { route in
                    let text: String
                    if m.type == "image" {
                        guard let encoded = m.imageBase64, encoded.utf8.count <= 240_000,
                              let data = Data(base64Encoded: encoded) else { throw TranslationImage.unreadable }
                        text = try await DocumentImageReader.quickText(.data(data))
                        try Task.checkCancellation()
                    } else { text = m.text ?? "" }
                    guard !text.isEmpty, text.utf8.count <= 65_536 else { throw PatterError(l("Select less text.", "请少选一些文字。")) }
                    let direction = TranslationDirection.resolve(text, primary: target, second: TranslationDirection.second(for: target))
                    let result = try await TextTranslationService.shared.translate(text, to: direction.target, snapshot: route)
                    let summary = TranslationEngineSummary(route)
                    return ["translation":result, "source":direction.source ?? "", "target":direction.target,
                            "engine":["model":summary.model, "provider":summary.provider, "host":summary.host, "exposure":"\(summary.exposure)"]]
                }
                return
            }
            if m.type == "open" {
                guard sessions.count < 48, sessions[m.session] == nil, !sessions.values.contains(where: {$0.tab == m.tab}),
                      let target = m.target, !target.isEmpty, target.utf8.count <= 64 else { throw PatterError("Invalid tab session") }
                TextTranslationService.prewarm(source: "com.google.Chrome", target: target)
                let title = String((m.name ?? "").split(whereSeparator: \.isNewline).joined(separator: " ").prefix(100))
                sessions[m.session] = Session(tab:m.tab,target:target,name:title.isEmpty ? "Chrome · \(m.tab)" : "Chrome · " + title)
                var row = Self.engine(); row["id"] = m.id
                reply(row); return
            } else {
                guard let s = sessions[m.session], s.tab == m.tab else { throw PatterError("Tab session expired") }
                switch m.type {
                case "startAudio":
                    if s.lease == nil {
                        sessions[m.session]?.lease = try BrowserCaptureLease.claimTab()
                        if s.captureStart == nil {
                            sessions[m.session]?.captureStart = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
                        }
                    }
                case "stopAudio":
                    cancel(m.session, kind: "audio")
                    sessions[m.session]?.lease = nil
                case "stopText":
                    cancel(m.session, kind: "text")
                case "close":
                    cancel(m.session)
                    sessions.removeValue(forKey:m.session)
                case "audio":
                    guard jobs.count < 32 else { throw PatterError("Patter is busy") }
                    guard s.lease != nil, let data = m.pcm16Base64, data.utf8.count <= 220000 else { throw PatterError("Invalid audio segment") }
                    jobs.append(m); pump(); return
                case "text", "texts":
                    let texts = m.type == "text" ? [m.text ?? ""] : m.texts ?? []
                    guard (1...64).contains(texts.count), texts.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 6400 }),
                          texts.reduce(0, { $0 + $1.utf8.count }) <= 65_536 else { throw PatterError("Invalid text length") }
                    try translateText(m) { route in
                        let result = try await s.document.translate(texts, target: s.target, engine: .init(route: route)) {
                            try await TextTranslationService.shared.translateBatch($0, to: s.target, snapshot: route)
                        }
                        return m.type == "text" ? ["translation":result[0]] : ["translations":result]
                    }
                    return
                default: throw PatterError("Unknown browser request")
                }
            }
            reply(["id":m.id])
        } catch { reply(["id":m.id,"error":error.localizedDescription]) }
    }
    /// What a page needs to know before it sends anything: where its text goes, and in what portions.
    private static func engine() -> [String:Any] {
        guard let engine = TranslationEngineSummary.current(source: "com.google.Chrome") else { return [:] }
        let local = engine.exposure == .thisMac
        return ["engine":["model":engine.model, "provider":engine.provider, "host":engine.host, "exposure":"\(engine.exposure)"],
                // The local model runs one request at a time. Small portions show the first lines sooner.
                "items":local ? 8 : TranslationBatch.maxItems, "characters":local ? 1_600 : TranslationBatch.maxCharacters, "parallel":local ? 1 : 4,
                "understood":UserDefaults.standard.stringArray(forKey: "understoodLanguages") ?? []]
    }
    private func translateText(_ request: BrowserMessage, _ perform: @escaping @MainActor (TextTranslationRoute) async throws -> [String:Any]) throws {
        guard textWork.count < 32, textWork[request.id] == nil else { throw PatterError(l("Patter is busy", "Patter 正忙")) }
        let route = try TextTranslationRoute.selected(source: "com.google.Chrome")
        textWork[request.id] = TextWork(request: request, started: Date(), task: Task {
            do { finishText(request, try await perform(route)) }
            catch { finishText(request, ["error":error.localizedDescription]) }
        })
    }
    private func finishText(_ request: BrowserMessage, _ fields: [String:Any]) {
        guard textWork.removeValue(forKey: request.id) != nil else { return }
        guard permitted else { revoke(); return }
        var row = fields; row["id"] = request.id
        reply(row)
    }
    private func cancel(_ key: String, kind: String? = nil) {
        if kind != "text" { stopRunner(key) }
        if kind != "audio" {
            sessions[key]?.document.clear()
            for (id, work) in textWork where work.request.session == key {
                work.task.cancel(); textWork[id] = nil
                reply(["id":id, "error":"Cancelled"])
            }
        }
        guard kind != "text" else { return }
        let affected: (BrowserMessage)->Bool = { $0.session == key }
        for request in jobs.filter(affected) { reply(["id":request.id,"error":"Cancelled"]) }
        jobs.removeAll(where:affected)
        if let current=busy, affected(current) {
            busy=nil; position=nil
            reply(["id":current.id,"error":"Cancelled"])
            pump()
        }
    }
    private func stopRunner(_ key: String) {
        sessions[key]?.runner?.stop()
        sessions[key]?.runner = nil
    }
    private func finish(_ request: BrowserMessage, _ fields: [String:Any]) {
        guard busy?.id == request.id else { return }
        busy=nil; position=nil; lastWork=Date()
        guard permitted else { revoke(); return }
        if sessions[request.session] != nil {
            var row=fields; row["id"]=request.id
            reply(row)
        }
        pump()
    }
    private func pump() {
        guard !exiting, busy == nil, !jobs.isEmpty else { return }
        let request = jobs.removeFirst()
        guard let session=sessions[request.session] else { pump(); return }
        busy=request; lastWork=Date()
        do {
            let base64PCM = request.pcm16Base64!
            guard let raw=Data(base64Encoded:base64PCM), !raw.isEmpty, raw.count<=160000,
                  raw.count.isMultiple(of:2) else { throw PatterError("Invalid 16 kHz PCM") }
            let sampleCount = raw.count / 2
            let now = UInt64(Date().timeIntervalSince1970 * 1000)
            let time = request.endTimeMs ?? now
            guard time >= now - 3_600_000, time <= now + 60_000 else { throw PatterError("Invalid audio position") }
            let end = time * 1_000_000
            position = AudioPosition(key: .init(source: UInt64(session.tab), epoch: session.epoch, segment: session.nextSegment),
                                     start: end - UInt64(sampleCount) * 62_500, end: end)
            sessions[request.session]?.nextSegment += 1
            let route = try RemoteConfiguration.load().route(source: "com.google.Chrome")
            let samples: [Float] = route.asr == nil ? [] : raw.withUnsafeBytes { bytes in
                stride(from:0,to:bytes.count,by:2).map { Float(Int16(littleEndian:bytes.loadUnaligned(fromByteOffset:$0,as:Int16.self))) / 32768 }
            }
            let worker = session.runner ?? RoutedInferenceWorker(asr:ModelLibrary.selectedURL(for:"asr"),mt:ModelLibrary.selectedURL(for:"mt"),
                                                 route:route,
                                                 diarizer:ModelLibrary.selectedDiarizer())
            sessions[request.session]?.runner = worker
            worker.run(samples:samples, pcm16Base64: route.asr == nil ? base64PCM : nil, streamPartials: false,
                       target:session.target,sourceID:request.session,route:route, original: { [weak self] original in
                DispatchQueue.main.async { self?.original(original, request: request) }
            }) { [weak self] result in
                DispatchQueue.main.async { self?.receiveResult(result,request:request) }
            }
        } catch { finish(request,["error":error.localizedDescription]) }
    }
    private func saveCaption(_ response: InferenceResult, request: BrowserMessage) {
        guard UserDefaults.standard.bool(forKey: "saveTranscripts"), let p = position, let session = sessions[request.session],
              let text = response.text, !text.isEmpty else { return }
        let line = Caption(id: p.key, sourceID: p.key.source, source: session.name, start: p.start, end: p.end,
                           text: text, translation: response.translation, speakerTurns: response.speakerTurns ?? [],
                           words: response.words, timelineOrigin: session.captureStart)
        archive.append(line, session: archiveSession, date: archiveDate, updateOnly: p.sentOriginal) { [weak self] error in
            self?.reply(["event":"notice", "session":request.session, "tab":request.tab,
                         "message":l("Transcript history", "转写历史") + " · " + error.localizedDescription])
        }
    }
    private func original(_ response: InferenceResult, request: BrowserMessage) {
        guard response.stage == nil || response.stage == "original",
              busy?.id == request.id, let text = response.text, !text.isEmpty, permitted else { return }
        saveCaption(response, request: request)
        position?.sentOriginal = true
        reply(["event":"original", "id":request.id, "session":request.session, "tab":request.tab, "text":text])
    }
    private func receiveResult(_ result: Result<InferenceResult,Error>, request: BrowserMessage) {
        guard busy?.id == request.id else { return }
        guard permitted else { revoke(); return }
        switch result {
        case .success(let response):
            saveCaption(response, request: request)
            var row: [String:Any]=["text":response.text ?? ""]
            if let translation=response.translation { row["translation"]=translation }
            if let error=response.translationError { row["notice"]=error }
            if let turns=response.speakerTurns, !turns.isEmpty {
                row["turns"] = turns.map { turn in
                    ["speakers":turn.speakers, "text":turn.text, "translation":turn.translation ?? ""] as [String:Any]
                }
            }
            finish(request,row)
        case .failure(let error):
            stopRunner(request.session)
            finish(request,["error":error.localizedDescription])
        }
    }
}
