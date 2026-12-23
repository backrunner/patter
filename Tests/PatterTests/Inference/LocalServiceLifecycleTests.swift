import Darwin
import Foundation
import XCTest
@testable import Patter

final class LocalServiceLifecycleTests: XCTestCase {
    func testQueuedFinalsLeadDraftsWithoutStarvingTextOrPreviews() {
        var schedule = LocalInferencePool.Schedule()
        let jobs: [LocalInferencePool.Schedule.Kind] = [.document, .draft, .final, .final, .draft]
        XCTAssertEqual((0..<7).map { _ in schedule.next(jobs) }, [2, 2, 2, 2, 0, 1, 2])
        XCTAssertEqual(schedule.next([.document, .draft]), 1)
        XCTAssertEqual(schedule.next([.document]), 0)
    }

    private func fixtureModel() throws -> LocalModelSetup {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let executable = dir.appending(path: "worker")
        try "#!/bin/sh\nexec /bin/sleep 60\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return LocalModelSetup(asr: dir, mt: nil, diarizer: nil, executable: executable)
    }

    func testStoppingOneSourceDoesNotReloadTheOtherSourcesModels() async throws {
        let pool = LocalInferencePool(), first = UUID(), second = UUID()
        defer { pool.shutdown() }
        pool.retain(owner: first)
        pool.retain(owner: second)
        let model = try fixtureModel()
        let original = try await pool.run(owner: second, setup: model) { worker, finish in
            finish(.success(.init(id: String(worker.process.processIdentifier))))
        }
        let (callbacks, ready) = AsyncStream<((LocalInferencePool.Reply) -> Void)>.makeStream()
        let cancelled = Task {
            defer { ready.finish() }
            return try await pool.run(owner: first, setup: model) { _, finish in
                ready.yield(finish)
            }
        }
        var decoding = callbacks.makeAsyncIterator()
        let finish = await decoding.next()
        pool.release(owner: first)
        finish?(.success(.init(id: "discard")))
        do { _ = try await cancelled.value; XCTFail("A stopped source returned a result") }
        catch is CancellationError {}
        let next = try await pool.run(owner: second, setup: model) { worker, finish in
            finish(.success(.init(id: String(worker.process.processIdentifier))))
        }
        XCTAssertEqual(next.id, original.id)
    }

    func testStalledCancelledSourceCannotBlockOtherSources() async throws {
        let pool = LocalInferencePool(), first = UUID(), second = UUID()
        defer { pool.shutdown() }
        pool.retain(owner: first)
        pool.retain(owner: second)
        let model = try fixtureModel()
        let started = expectation(description: "Worker blocked waiting for a reply")
        let cancelled = Task {
            try await pool.run(owner: first, setup: model) { worker, finish in
                worker.submit(.init(text: "stalled"), original: nil, completion: finish)
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 5)
        pool.release(owner: first)
        let resumed = expectation(description: "A replacement worker serves the remaining source")
        let remaining = Task {
            try await pool.run(owner: second, setup: model) { _, finish in
                resumed.fulfill()
                finish(.success(.init(id: "remaining")))
            }
        }
        await fulfillment(of: [resumed], timeout: 5)
        do { _ = try await cancelled.value; XCTFail("Cancelled work completed") }
        catch is CancellationError {}
        let result = try await remaining.value
        XCTAssertEqual(result.id, "remaining")
    }

    func testFinalOwnerWaitsForInFlightDocumentThenUnloadsWithoutIdleTimeout() async throws {
        let model = try fixtureModel()
        let pool = LocalInferencePool(), first = UUID(), second = UUID()
        defer { pool.shutdown() }
        pool.retain(owner: first); pool.retain(owner: second)
        let identity = try await pool.run(owner: first, setup: model, requiresLiveOwner: true) { worker, finish in
            finish(.success(.init(id: String(worker.process.processIdentifier))))
        }
        let pid = try XCTUnwrap(pid_t(identity.id))
        pool.release(owner: first)
        XCTAssertEqual(kill(pid, 0), 0)
        let started = expectation(description: "Document owns the model slot"), gate = DispatchSemaphore(value: 0)
        let document = Task {
            try await pool.run(owner: nil, setup: model) { worker, finish in
                XCTAssertEqual(worker.process.processIdentifier, pid)
                started.fulfill()
                DispatchQueue.global().async {
                    _ = gate.wait(timeout: .now() + 2)
                    finish(.success(.init(id: "document", translation: "完成")))
                }
            }
        }
        await fulfillment(of: [started], timeout: 3)
        pool.release(owner: second)
        XCTAssertEqual(kill(pid, 0), 0)
        gate.signal()
        let result = try await document.value
        XCTAssertEqual(result.translation, "完成")
        for _ in 0..<200 where kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotEqual(kill(pid, 0), 0)

        do {
            _ = try await pool.run(owner: first, setup: model, requiresLiveOwner: true) { _, _ in XCTFail("A closed owner submitted late work") }
            XCTFail("A closed owner was accepted")
        } catch is CancellationError {}
    }

    func testLengthPrefixedJSONWritevRoundtripsExactPayload() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(Darwin.pipe(&fds), 0)
        defer { Darwin.close(fds[0]); Darwin.close(fds[1]) }
        let payload = Data(repeating: 0x5A, count: 40_000)
        DispatchQueue.global().async {
            try? LengthPrefixedJSON.write(payload, to: fds[1], limit: 65_536)
        }
        let decoded = try LengthPrefixedJSON.read(from: fds[0], limit: 65_536)
        XCTAssertEqual(decoded, payload)
    }

    func testSigtermIgnoringWorkerCannotDeadlockPoolOnCancel() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let stubborn = dir.appending(path: "stubborn-worker")
        try "#!/bin/sh\ntrap '' TERM\nsleep 60\n".write(to: stubborn, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stubborn.path)
        let setup = LocalModelSetup(asr: dir, mt: nil, diarizer: nil, executable: stubborn)

        let pool = LocalInferencePool()
        defer { pool.shutdown() }
        let first = UUID(), second = UUID()
        pool.retain(owner: first)
        pool.retain(owner: second)

        let started = expectation(description: "Stubborn worker started")
        var stubbornPID: pid_t = 0
        let stuck = Task {
            try await pool.run(owner: first, setup: setup) { worker, finish in
                stubbornPID = worker.process.processIdentifier
                worker.submit(.init(text: "hang"), original: nil, completion: finish)
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 5)
        pool.release(owner: first)

        let healthySetup = try fixtureModel()
        let next = try await pool.run(owner: second, setup: healthySetup) { _, finish in
            finish(.success(.init(id: "recovered")))
        }
        XCTAssertEqual(next.id, "recovered")
        do { _ = try await stuck.value; XCTFail("Cancelled stubborn job succeeded") }
        catch is CancellationError {}
        for _ in 0..<60 where stubbornPID > 0 && kill(stubbornPID, 0) == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        if stubbornPID > 0 {
            XCTAssertNotEqual(kill(stubbornPID, 0), 0, "SIGKILL escalation must terminate SIGTERM-ignoring child")
        }
    }
}
