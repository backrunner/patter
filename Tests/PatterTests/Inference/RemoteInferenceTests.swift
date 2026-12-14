import AVFAudio
import Foundation
import Network
import PatterLanguageKit
import XCTest
@testable import Patter

private final class WorkerPIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var pids = [pid_t]()
    func record(_ worker: InferenceWorker) { lock.withLock { pids.append(worker.process.processIdentifier) } }
    var values: [pid_t] { lock.withLock { pids } }
}

private final class StalledConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var connections = [NWConnection]()
    func add(_ connection: NWConnection) { lock.withLock { connections.append(connection) } }
    func cancel() {
        let current = lock.withLock { let old = connections; connections.removeAll(); return old }
        for connection in current { connection.cancel() }
    }
}

final class RemoteInferenceTests: XCTestCase {
    func testCoherePreferencesAndLocalWorkerProtocol() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(CohereTranscription.preferences(defaults), .init())
        defaults.set("yue", forKey: "cohereLanguage")
        XCTAssertEqual(CohereTranscription.preferences(defaults).language, "auto")
        defaults.set("zh", forKey: "cohereLanguage")
        defaults.set(true, forKey: "cohereClean")
        defaults.set(true, forKey: "cohereWordTimestamps")
        let request = LocalInferenceInput(isDraft: true, cohere: .preferences(defaults))
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(LocalInferenceInput.self, from: JSONEncoder().encode(request))
        XCTAssertEqual(decoded.cohere, .init(language: "zh", clean: true, wordTimestamps: true))
        let json = #"{"id":"1","text":"你好","words":[{"word":"你好","start":0.1,"end":0.5}]}"#
        let reply = try decoder.decode(InferenceResult.self, from: Data(json.utf8))
        XCTAssertEqual(reply.words, [.init(word: "你好", start: 0.1, end: 0.5)])
        XCTAssertNil(try decoder.decode(InferenceResult.self, from: Data(#"{"id":"1"}"#.utf8)).words)
    }

    func testEndpointsAndWaveEnvelope() throws {
        XCTAssertEqual(try RemoteProfile.address("https://model.local").path,"/v1")
        XCTAssertEqual(try RemoteProfile.address("https://model.local/gateway/v1/").path,"/gateway/v1")
        XCTAssertNoThrow(try RemoteProfile.address("http://127.0.0.1:9876"))
        XCTAssertThrowsError(try RemoteProfile.address("http://model.local"))
        XCTAssertThrowsError(try RemoteProfile.address("https://user:pass@model.local"))
        let wav = RemoteEndpoint.wav([-1,0,1])
        XCTAssertEqual(String(decoding:wav[0..<4],as:UTF8.self),"RIFF")
        XCTAssertEqual(Array(wav.suffix(6)), [0,128,0,0,255,127])
        var reply = InferenceResult(id:"test", text:"Mixed", language:"English")
        reply.languages = ["English","Chinese"]
        XCTAssertFalse(RoutedInferenceWorker.shouldSkip(reply,target:"Chinese",understood:[]))
        XCTAssertTrue(RoutedInferenceWorker.shouldSkip(reply,target:"Chinese",understood:["English"]))
        reply.languages = ["en", "zh-Hans"]
        XCTAssertTrue(RoutedInferenceWorker.shouldSkip(reply, target:"Chinese", understood:["English"]))
        reply.languages = ["en"]
        reply.text = "The library has opened 新图书馆。"
        XCTAssertFalse(RoutedInferenceWorker.shouldSkip(reply, target:"English", understood:[]))
        XCTAssertTrue(RoutedInferenceWorker.sameLanguage("English", nil, "The public library has opened its doors to everyone."))
        XCTAssertFalse(RoutedInferenceWorker.sameLanguage("English", "en", "The library has opened 新图书馆。"))
    }

    func speech(in temporary: URL, voice: String = "Samantha", words: String = "The library is open.") throws -> [Float] {
        let fixture = temporary.appending(path:"source.wav")
        let say = Process(); say.executableURL = URL(fileURLWithPath:"/usr/bin/say")
        say.arguments = ["-v",voice,"-o",fixture.path,"--file-format=WAVE","--data-format=LEI16@16000",words]
        try say.run(); say.waitUntilExit(); XCTAssertEqual(say.terminationStatus,0)
        let file = try AVAudioFile(forReading:fixture, commonFormat:.pcmFormatFloat32, interleaved:false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:file.processingFormat, frameCapacity:AVAudioFrameCount(file.length)))
        try file.read(into:buffer)
        return Array(UnsafeBufferPointer(start:buffer.floatChannelData![0],count:Int(buffer.frameLength)))
    }

    func testLocalPowerPolicyKeepsFinalCaptionsWhileHot() async throws {
        XCTAssertTrue(CaptionPowerMode.lowPower.allowsDraft(last: nil, now: 1))
        XCTAssertFalse(CaptionPowerMode.lowPower.allowsDraft(last: 5, now: 2_000_000_005))
        XCTAssertTrue(CaptionPowerMode.lowPower.allowsDraft(last: 5, now: 3_000_000_005))
        guard let worker = ProcessInfo.processInfo.environment["PATTER_TEST_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_WORKER to exercise the local thermal policy.")
        }
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let samples = try speech(in: temporary)
        let file = temporary.appending(path: "playback.wav")
        try RemoteEndpoint.wav(samples).write(to: file)
        let pipeline = LivePipeline(executable: URL(fileURLWithPath: worker), readPowerMode: { .hot })
        defer { pipeline.shutdown() }
        let hot = expectation(description: "Thermal status reached interface")
        let cooled = expectation(description: "Thermal notice cleared after EOF")
        let translated = expectation(description: "Final bilingual caption delivered")
        pipeline.onEvent = { event in
            switch event {
            case .powerMode(.hot): hot.fulfill()
            case .powerMode(.normal): cooled.fulfill()
            case .preview: XCTFail("Hot local inference should omit speculative drafts")
            case .caption(let caption):
                if caption.text.localizedCaseInsensitiveContains("library"), caption.translation?.contains("图书馆") == true {
                    translated.fulfill()
                }
            case .issue(let error), .sessionFailure(let error): XCTFail(error)
            default: break
            }
        }
        pipeline.startFile(file, id: 45, models: ModelLibrary.root, translation: "Chinese")
        await fulfillment(of: [hot, translated, cooled], timeout: 25, enforceOrder: true)
    }

    func testIndependentCompatibleEndpoints() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let asrURL = env["PATTER_TEST_STANDARD_ASR_URL"], let mtURL = env["PATTER_TEST_STANDARD_MT_URL"] else {
            throw XCTSkip("Set independent ASR and MT endpoints to run interoperability verification.")
        }
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let samples = try speech(in: temporary)
        let asr = RemoteProfile(name: "Independent ASR", baseURL: try RemoteProfile.address(asrURL),
                                asrModel: env["PATTER_TEST_STANDARD_ASR_MODEL"] ?? "whisper-1")
        let mt = RemoteProfile(name: "Independent MT", baseURL: try RemoteProfile.address(mtURL),
                               mtModel: env["PATTER_TEST_STANDARD_MT_MODEL"] ?? "default_model")
        let transcriber = try RemoteEndpoint(asr, token: "")
        let translator = try RemoteEndpoint(mt, token: "")
        let reply = try await transcriber.transcribe(samples)
        let text = try XCTUnwrap(reply.text)
        XCTAssertTrue(text.localizedCaseInsensitiveContains("library"), text)
        let translation = try await translator.translate(text, to: "Chinese")
        XCTAssertTrue(translation.contains("图书馆") || translation.contains("圖書館"), translation)
    }

    @MainActor
    func testRouteChangeStartsANewEpochOnlyForAffectedFile() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        try RemoteEndpoint.wav([Float](repeating: 0, count: 16_000 * 12)).write(to: file)
        let pipeline = LivePipeline()
        defer { pipeline.shutdown() }
        let started = expectation(description: "both sources started")
        started.expectedFulfillmentCount = 2
        let switched = expectation(description: "only first source restarts")
        let closed = expectation(description: "both sources stopped with correct epochs")
        closed.expectedFulfillmentCount = 2
        var epochs = [UInt64: [UInt64]]()
        pipeline.onEvent = { event in
            switch event {
            case let .started(id, epoch, _):
                epochs[id, default: []].append(epoch)
                if epochs[id]?.count == 1 { started.fulfill() }
                else { XCTAssertEqual(id, 11); switched.fulfill() }
            case let .stopped(id, epoch):
                XCTAssertEqual(epochs[id]?.last, epoch)
                closed.fulfill()
            case let .issue(message): XCTFail(message)
            default: break
            }
        }
        pipeline.startFile(file, id: 11, models: ModelLibrary.root, translation: nil)
        pipeline.startFile(file, id: 12, models: ModelLibrary.root, translation: nil)
        await fulfillment(of: [started], timeout: 4)
        let endpoint = try RemoteEndpoint(RemoteProfile(name: "Test", baseURL: RemoteProfile.address("http://127.0.0.1:1")), token: "")
        pipeline.changeRoutes([11: InferenceRoute(mt: endpoint)])
        await fulfillment(of: [switched], timeout: 3)
        pipeline.stopAll()
        await fulfillment(of: [closed], timeout: 3)
        XCTAssertEqual(epochs[11]?.count, 2)
        XCTAssertNotEqual(epochs[11]?.first, epochs[11]?.last)
        XCTAssertEqual(epochs[12]?.count, 1)
    }

    func testRealTextAndCaptionsShareWorkerAndReleaseOnPressure() async throws {
        guard let workerPath = ProcessInfo.processInfo.environment["PATTER_TEST_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_WORKER to verify MLX process residency.")
        }
        let setup = LocalModelSetup(asr: ModelLibrary.selectedURL(for: "asr"),
                                    mt: ModelLibrary.selectedURL(for: "mt"), diarizer: nil,
                                    executable: URL(fileURLWithPath: workerPath))
        let pool = LocalInferencePool()
        defer { pool.shutdown() }
        let owner = UUID()
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let samples = try speech(in: temporary)
        let pids = WorkerPIDs()
        async let audio = pool.run(owner: owner, setup: setup) { worker, done in
            pids.record(worker)
            worker.run(samples: samples, target: nil, completion: done)
        }
        async let text = pool.run(owner: nil, setup: setup) { worker, done in
            pids.record(worker)
            worker.translate("The library is open.", to: "Chinese", completion: done)
        }
        let (asr, mt) = try await (audio, text)
        XCTAssertTrue(asr.text?.localizedCaseInsensitiveContains("library") == true)
        XCTAssertTrue(mt.translation?.contains("图书馆") == true)
        let ids = pids.values
        XCTAssertEqual(ids.count, 2)
        XCTAssertEqual(ids.first, ids.last)
        let first = try XCTUnwrap(ids.first)
        XCTAssertEqual(kill(first, 0), 0)
        pool.reclaimMemory()
        for _ in 0..<200 where kill(first, 0) == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotEqual(kill(first, 0), 0, "Memory pressure must release the idle model process")

        let next = try await pool.run(owner: owner, setup: setup) { worker, done in
            pids.record(worker)
            worker.translate("The train has arrived.", to: "Chinese", completion: done)
        }
        XCTAssertTrue(next.translation?.contains("火车") == true)
        let replacement = try XCTUnwrap(pids.values.last)
        XCTAssertNotEqual(first, replacement)
        pool.release(owner: owner)
        for _ in 0..<200 where kill(replacement, 0) == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotEqual(kill(replacement, 0), 0, "Last owner stopping must release the child")
    }

    @MainActor
    func testSlowRemoteSourceDoesNotBlockLiveLocalFile() async throws {
        guard let workerPath = ProcessInfo.processInfo.environment["PATTER_TEST_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_WORKER to run source concurrency verification.")
        }
        let queue = DispatchQueue(label: "patter.test.stalled-endpoint")
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let opened = expectation(description: "loopback endpoint ready")
        let stalled = expectation(description: "first source sent audio")
        listener.stateUpdateHandler = { state in
            if case .ready = state { opened.fulfill() }
        }
        let connections = StalledConnections()
        listener.newConnectionHandler = { connection in
            connections.add(connection)
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                if data?.isEmpty == false { stalled.fulfill() }
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [opened], timeout: 4)
        defer { connections.cancel() }
        let address = try RemoteProfile.address("http://127.0.0.1:\(try XCTUnwrap(listener.port).rawValue)/v1")
        let slow = try RemoteEndpoint(RemoteProfile(name: "Delayed ASR", baseURL: address), token: "")
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let samples = try speech(in: temporary)
        let file = temporary.appending(path: "input.wav")
        try RemoteEndpoint.wav(samples).write(to: file)
        let pipeline = LivePipeline(executable: URL(fileURLWithPath: workerPath))
        defer { pipeline.shutdown() }
        let local = expectation(description: "local source finished while remote connection was stalled")
        pipeline.onEvent = { event in
            switch event {
            case let .caption(caption) where caption.sourceID == 102:
                if caption.text.localizedCaseInsensitiveContains("library") { local.fulfill() }
            case let .issue(error): XCTFail(error)
            default: break
            }
        }
        pipeline.startFile(file, id: 101, models: ModelLibrary.root, translation: nil, route: InferenceRoute(asr: slow))
        await fulfillment(of: [stalled], timeout: 6)
        pipeline.startFile(file, id: 102, models: ModelLibrary.root, translation: nil)
        await fulfillment(of: [local], timeout: 12)
    }

    func testPairedTLSHostAndFourStagePlacements() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let hostPath = env["PATTER_TEST_HOST"], let workerPath = env["PATTER_TEST_WORKER"] else {
            throw XCTSkip("Set PATTER_TEST_HOST and PATTER_TEST_WORKER to run real MLX loopback inference.")
        }
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at:temporary, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:temporary) }
        let asr = ModelLibrary.selectedURL(for:"asr",in:ModelLibrary.root)
        let mt = ModelLibrary.selectedURL(for:"mt",in:ModelLibrary.root)
        let workerURL = URL(fileURLWithPath:workerPath)
        let samples = try speech(in: temporary)

        let host = Process(); host.executableURL = URL(fileURLWithPath:hostPath)
        host.arguments = ["127.0.0.1:0",temporary.appending(path:"identity").path,workerPath,asr.path,mt.path]
        let diarizer = env["PATTER_TEST_DIARIZER"].map { URL(fileURLWithPath:$0) }
        if let diarizer { host.arguments?.append(diarizer.path) }
        if let vad = env["PATTER_TEST_VAD"] { host.arguments?.append(contentsOf:["--vad", vad]) }
        let input = Pipe(), output = Pipe()
        host.standardInput = input; host.standardOutput = output
        try host.run()
        defer {
            try? input.fileHandleForWriting.close()
            host.waitUntilExit()
        }
        var pending = Data()
        func event(_ name:String) throws -> [String:Any] {
            while true {
                if let lf = pending.firstIndex(of:10) {
                    let line = Data(pending[..<lf]); pending.removeSubrange(...lf)
                    let row = try XCTUnwrap(JSONSerialization.jsonObject(with:line) as? [String:Any])
                    if row["event"] as? String == name { return row }
                } else {
                    var fd = pollfd(fd:output.fileHandleForReading.fileDescriptor,events:Int16(POLLIN),revents:0)
                    guard poll(&fd,1,12_000) == 1 else { throw PatterError("Timed out waiting for host \(name)") }
                    let data = output.fileHandleForReading.availableData
                    guard !data.isEmpty else { throw PatterError("Host stopped before \(name)") }
                    pending.append(data)
                }
            }
        }
        func command(_ body:[String:Any]) throws {
            var data = try JSONSerialization.data(withJSONObject:body); data.append(10)
            try input.fileHandleForWriting.write(contentsOf:data)
        }
        let ready = try event("ready")
        let port = try XCTUnwrap(ready["port"] as? Int), pin = try XCTUnwrap(ready["pin"] as? String)
        let url = try RemoteProfile.address("https://127.0.0.1:\(port)")
        let profile = RemoteProfile(name:"Test host",baseURL:url,pin:pin)
        _ = try event("devices")
        try command(["action":"invite"])
        let code = try XCTUnwrap(try event("invite")["code"] as? String)
        let unpaired = try RemoteEndpoint(profile,token:"")
        do { _ = try await unpaired.models(); XCTFail("Unpaired client was accepted") } catch {}
        var impostor = profile; impostor.pin = String(repeating:"0",count:64)
        do { _ = try await RemoteEndpoint(impostor,token:"").pair(code:code); XCTFail("Wrong certificate was accepted") } catch {}
        let token = try await unpaired.pair(code:code)
        let devices = try XCTUnwrap(try event("devices")["devices"] as? [[String:Any]])
        let deviceID = try XCTUnwrap(devices.first?["id"] as? String)
        do { _ = try await unpaired.pair(code:code); XCTFail("Pairing code could be reused") } catch {}
        let remote = try RemoteEndpoint(profile,token:token)
        let ids = try await remote.models()
        XCTAssertEqual(Set(ids),["patter-asr","patter-mt"])
        // Cancel during the first cold ASR while the host owns a child. A cancelled
        // network task alone would leave this child running for the idle TTL.
        func children() -> Int32 {
            var pids = [pid_t](repeating:0,count:8)
            return pids.withUnsafeMutableBytes { proc_listchildpids(host.processIdentifier,$0.baseAddress,Int32($0.count)) }
        }
        let pendingAudio = Task { try await remote.transcribe(Array(repeating:samples,count:8).flatMap { $0 }) }
        for _ in 0..<200 where children() == 0 { try await Task.sleep(nanoseconds:5_000_000) }
        XCTAssertGreaterThan(children(),0)
        pendingAudio.cancel()
        do { _ = try await pendingAudio.value; XCTFail("Cancelled ASR completed") } catch {}
        for _ in 0..<200 where children() > 0 { try await Task.sleep(nanoseconds:10_000_000) }
        XCTAssertEqual(children(),0)
        for (name, route) in [("local",InferenceRoute.local),("remote ASR",InferenceRoute(asr:remote)),("remote MT",InferenceRoute(mt:remote)),("remote both",InferenceRoute(asr:remote,mt:remote))] {
            let unavailable = temporary.appending(path:"no-local-weights")
            let runner = RoutedInferenceWorker(asr:route.asr == nil ? asr : unavailable,mt:route.mt == nil ? mt : unavailable,route:route,executable:workerURL)
            let result: InferenceResult
            do {
                defer { runner.stop() }
                result = try await withCheckedThrowingContinuation { cont in runner.run(samples:samples,target:"Chinese") { cont.resume(with:$0) } }
            }
            XCTAssertTrue(result.text?.localizedCaseInsensitiveContains("library") == true, name)
            XCTAssertTrue(result.translation?.contains("图书馆") == true || result.translation?.contains("圖書館") == true, name + " · " + (result.translationError ?? result.translation ?? "missing"))
        }
        if let diarizer, let alternating = env["PATTER_TEST_SPEAKERS"] {
            let audio = try AVAudioFile(forReading:URL(fileURLWithPath:alternating),commonFormat:.pcmFormatFloat32,interleaved:false)
            XCTAssertEqual(audio.processingFormat.sampleRate,16000); XCTAssertEqual(audio.processingFormat.channelCount,1)
            let out = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat:audio.processingFormat,frameCapacity:AVAudioFrameCount(audio.length)))
            try audio.read(into:out)
            let input = Array(UnsafeBufferPointer(start:out.floatChannelData![0],count:Int(out.frameLength)))
            for route in [InferenceRoute(mt:remote), InferenceRoute(asr:remote)] {
                let runner = RoutedInferenceWorker(asr:asr,mt:mt,route:route,diarizer:diarizer,executable:workerURL)
                defer { runner.stop() }
                let result:InferenceResult = try await withCheckedThrowingContinuation { cont in
                    runner.run(samples:input,target:"Chinese",sourceID:UUID().uuidString) { cont.resume(with:$0) }
                }
                let turns = try XCTUnwrap(result.speakerTurns)
                XCTAssertEqual(turns.map(\.speakers),[[1],[2]])
                XCTAssertTrue(turns.first?.translation?.contains("图书馆") == true)
                XCTAssertTrue(turns.last?.translation?.contains("火车") == true)
                let traditional: InferenceResult = try await withCheckedThrowingContinuation { continuation in
                    runner.run(samples: input, target: "zh-Hant", sourceID: UUID().uuidString) { continuation.resume(with: $0) }
                }
                XCTAssertEqual(traditional.speakerTurns?.map(\.text), turns.map(\.text))
                XCTAssertTrue(traditional.speakerTurns?.first?.translation?.contains("圖書館") == true)
                XCTAssertTrue(traditional.speakerTurns?.last?.translation?.contains("火車") == true)
            }
        }
        let chinese = try speech(in: temporary, voice: "Tingting", words: "图书馆准备开门，读者可以借书。")
        let asrOnly = try await remote.transcribe(chinese)
        let original = try XCTUnwrap(asrOnly.text)
        XCTAssertTrue(original.contains("图书馆") || original.contains("圖書館"))
        XCTAssertNil(asrOnly.translation)
        for route in [InferenceRoute.local, InferenceRoute(asr: remote), InferenceRoute(mt: remote), InferenceRoute(asr: remote, mt: remote)] {
            let runner = RoutedInferenceWorker(asr: asr, mt: nil, route: route, executable: workerURL)
            defer { runner.stop() }
            for (target, fragment) in [("zh-Hant", "圖書館"), ("zh-Hans", "图书馆")] {
                let response: InferenceResult = try await withCheckedThrowingContinuation { continuation in
                    runner.run(samples: chinese, target: target) { continuation.resume(with: $0) }
                }
                XCTAssertNil(response.translationError)
                XCTAssertEqual(response.text, original)
                XCTAssertTrue((response.translation ?? response.text)?.contains(fragment) == true)
            }
        }
        if let path = env["PATTER_TEST_UNASSIGNED_SPEECH"] {
            let audio = try AVAudioFile(forReading: URL(fileURLWithPath: path), commonFormat: .pcmFormatFloat32, interleaved: false)
            let data = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
            try audio.read(into: data)
            let input = Array(UnsafeBufferPointer(start: data.floatChannelData![0], count: Int(data.frameLength)))
            for route in [InferenceRoute.local, InferenceRoute(asr: remote), InferenceRoute(mt: remote), InferenceRoute(asr: remote, mt: remote)] {
                let runner = RoutedInferenceWorker(asr: asr, mt: mt, route: route, executable: workerURL)
                defer { runner.stop() }
                let response: InferenceResult = try await withCheckedThrowingContinuation { continuation in
                    runner.run(samples: input, target: "Spanish") { continuation.resume(with: $0) }
                }
                XCTAssertTrue(Set(response.languages ?? []).isSuperset(of: ["Portuguese", "Spanish"]))
                XCTAssertNil(response.translationError)
                XCTAssertFalse((response.translation ?? "").isEmpty, "Unassigned acoustic language must still produce a translation")
            }
        }
        for allowsAudio in [false, true] {
            try command(["action":"invite", "audio":allowsAudio, "text":!allowsAudio])
            let invitation = try XCTUnwrap(try event("invite")["code"] as? String)
            let restricted = try RemoteEndpoint(profile, token: try await unpaired.pair(code: invitation))
            _ = try event("devices")
            let ids = try await restricted.models()
            XCTAssertEqual(ids, allowsAudio ? ["patter-asr"] : ["patter-mt"])
            do {
                if allowsAudio { _ = try await restricted.translate("Hello.", to: "Chinese") }
                else { _ = try await restricted.transcribe(samples) }
                XCTFail("A stage outside the granted scope was accepted")
            } catch { XCTAssertTrue(error.localizedDescription.contains("403")) }
        }
        try command(["action":"revoke","id":deviceID])
        while let rows = try event("devices")["devices"] as? [[String:Any]], rows.contains(where: { $0["id"] as? String == deviceID }) {}
        do { _ = try await remote.models(); XCTFail("Revoked client was accepted") } catch {}
    }
}
