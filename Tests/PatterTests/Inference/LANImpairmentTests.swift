import Foundation
import XCTest
@testable import Patter

private struct LoopbackLab: Decodable {
    let folder: String
    let direct, relay: Int
    let pin, code: String

    var directory: URL { URL(fileURLWithPath: folder) }

    func endpoint(_ scenario: String, token: String) throws -> RemoteEndpoint {
        let address = scenario == "direct" ? "https://127.0.0.1:\(direct)/v1" : "https://127.0.0.1:\(relay)/\(scenario)/v1"
        return try RemoteEndpoint(RemoteProfile(name: "Local test host", baseURL: RemoteProfile.address(address), pin: pin), token: token)
    }

    func marker(_ name: String) async throws -> [String: Any] {
        let mark = directory.appending(path: name)
        for _ in 0..<750 {
            if let data = try? Data(contentsOf: mark), let row = try JSONSerialization.jsonObject(with: data) as? [String: Any] { return row }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw PatterError("Relay did not reach \(name)")
    }
}

extension RemoteInferenceTests {
    @MainActor
    func testLoopbackNetworkImpairment() async throws {
        guard let config = ProcessInfo.processInfo.environment["PATTER_LAN_LAB"] else {
            throw XCTSkip("Run bench/session/lan-impairment to start an isolated TLS host and relay.")
        }
        let lab = try JSONDecoder().decode(LoopbackLab.self, from: Data(config.utf8))
        let samples = try speech(in: lab.directory)
        let token = try await lab.endpoint("direct", token: "").pair(code: lab.code)
        let paths = ["direct", "clean", "jitter"]
        let endpoints = try paths.map { try lab.endpoint($0, token: token) }
        var timings = [String: [Double]]()
        var report = [String: Any]()
        defer {
            report["asrMilliseconds"] = timings
            report["sampleCount"] = samples.count
            let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try? data?.write(to: lab.directory.appending(path: "measurements.json"))
        }
        func measure(_ work: () async throws -> Void) async throws -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            try await work()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        func verify(_ remote: RemoteEndpoint) async throws {
            let result = try await remote.transcribe(samples)
            XCTAssertTrue(result.text?.localizedCaseInsensitiveContains("library") == true)
        }
        for peer in endpoints { try await verify(peer) }
        // Rotate the first route so temperature and clock drift affect all paths.
        for round in 0..<32 {
            for position in paths.indices {
                let i = (position + round) % paths.count
                let elapsed = try await measure { try await verify(endpoints[i]) }
                timings[paths[i], default: []].append(elapsed)
            }
        }
        let busy = try lab.endpoint("busy", token: token)
        report["busyRecoveryMs"] = try await measure { try await verify(busy) }

        let longAudio = Array(repeating: samples, count: 16).flatMap { $0 }
        let blockers = try (0..<6).map { _ -> Task<InferenceResult, Error> in
            let peer = try lab.endpoint("direct", token: token)
            return Task { try await peer.transcribe(longAudio) }
        }
        defer { for task in blockers { task.cancel() } }
        _ = try await lab.marker("host-saturated")
        let crowded = try lab.endpoint("hostbusy", token: token)
        let recovered = Task { try await measure { try await verify(crowded) } }
        let full = try await lab.marker("hostbusy-arrived")
        XCTAssertEqual(full["status"] as? Int, 429)
        for task in blockers { task.cancel() }
        for task in blockers { _ = await task.result }
        report["hostBusyRecoveryMs"] = try await recovered.value
        let dropped = try lab.endpoint("drop", token: token)
        do {
            try await verify(dropped)
            XCTFail("A closed connection yielded a caption")
        } catch { report["dropError"] = (error as NSError).code }
        try await verify(endpoints[0])
        let repeatEndpoint = try lab.endpoint("repeat", token: token)
        try await verify(repeatEndpoint)
        let duplicate = try await lab.marker("repeat-duplicate")
        XCTAssertEqual(duplicate["status"] as? Int, 409, "A completed request ID was executed again")

        let early = try lab.endpoint("early", token: token)
        let obsolete = Task { try await early.transcribe(samples) }
        _ = try await lab.marker("early-held")
        obsolete.cancel()
        do { _ = try await obsolete.value; XCTFail("Cancelled operation returned an original caption") } catch {}
        let cancel = try await lab.marker("early-cancelled")
        let delayed = try await lab.marker("early-arrived")
        XCTAssertEqual(cancel["status"] as? Int, 204)
        XCTAssertEqual(cancel["request"] as? Int, delayed["request"] as? Int)
        XCTAssertEqual(delayed["status"] as? Int, 409, "The host executed an upload after accepting its cancellation")

        let late = try lab.endpoint("late", token: token)
        let pipeline = LivePipeline()
        defer { pipeline.shutdown() }
        let file = lab.directory.appending(path: "source.wav")
        var epochs = [UInt64: [UInt64]]()
        var published = [Caption]()
        let healthy = expectation(description: "Independent source delivered while old result is held")
        let replacement = expectation(description: "Reopened source delivered its new caption")
        pipeline.onEvent = { event in
            switch event {
            case let .started(id, epoch, _): epochs[id, default: []].append(epoch)
            case let .caption(line):
                published.append(line)
                if line.sourceID == 52 { healthy.fulfill() }
                if line.sourceID == 51 && line.id.epoch == epochs[51]?.last && epochs[51]?.count == 2 { replacement.fulfill() }
            case let .issue(message), let .sessionFailure(message): XCTFail(message)
            default: break
            }
        }
        pipeline.startFile(file, id: 51, models: ModelLibrary.root, translation: nil, route: .init(asr: late))
        _ = try await lab.marker("late-held")
        let started = DispatchTime.now().uptimeNanoseconds
        pipeline.startFile(file, id: 52, models: ModelLibrary.root, translation: nil, route: .init(asr: endpoints[0]))
        await fulfillment(of: [healthy], timeout: 6)
        report["otherTrackMs"] = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        XCTAssertFalse(FileManager.default.fileExists(atPath: lab.directory.appending(path: "late-released").path))
        pipeline.stop(51)
        pipeline.startFile(file, id: 51, models: ModelLibrary.root, translation: nil, route: .init(asr: endpoints[0]))
        await fulfillment(of: [replacement], timeout: 6)
        _ = try await lab.marker("late-released")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(epochs[51]?.count, 2)
        XCTAssertEqual(epochs[52]?.count, 1)
        XCTAssertEqual(published.count, 2)
        XCTAssertTrue(published.allSatisfy { $0.id.epoch == epochs[$0.sourceID]?.last && $0.text.localizedCaseInsensitiveContains("library") })
        report["captions"] = published.map { ["source": $0.sourceID, "epoch": $0.id.epoch, "segment": $0.id.segment] }
        report["epochs"] = epochs.reduce(into: [String: [UInt64]]()) { $0[String($1.key)] = $1.value }
    }
}
