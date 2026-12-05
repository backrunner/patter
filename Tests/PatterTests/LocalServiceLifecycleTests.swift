import Darwin
import Foundation
import XCTest
@testable import Patter

final class LocalServiceLifecycleTests: XCTestCase {
    func testFinalOwnerWaitsForInFlightDocumentThenUnloadsWithoutIdleTimeout() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let executable = dir.appending(path: "worker")
        try "#!/bin/sh\nexec /bin/sleep 60\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let model = LocalModelSetup(asr: dir, mt: nil, diarizer: nil, executable: executable)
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
}
