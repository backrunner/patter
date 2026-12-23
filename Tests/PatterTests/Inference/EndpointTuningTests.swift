import AppKit
import Network
import SwiftUI
import XCTest
@testable import Patter

/// A loopback endpoint that answers each chat request with a closure.
private final class MockEndpoint: @unchecked Sendable {
    struct Reply { var status = 200; var headers: [String: String] = [:]; var body = Data() }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "mock-endpoint", attributes: .concurrent)
    private let lock = NSLock()
    private var bodies: [[String: Any]] = []
    private var running = 0, peak = 0
    private let answer: @Sendable ([String: Any], Int) -> Reply

    init(_ answer: @escaping @Sendable ([String: Any], Int) -> Reply) async throws {
        self.answer = answer
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue); self.receive(connection, Data())
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: queue)
        }
        listener.stateUpdateHandler = nil
    }
    deinit { listener.cancel() }
    var requests: [[String: Any]] { lock.withLock { bodies } }
    var mostAtOnce: Int { lock.withLock { peak } }
    func endpoint(model: String = "fixture") throws -> RemoteEndpoint {
        try RemoteEndpoint(RemoteProfile(id: UUID(), name: "Mock", baseURL: URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/v1")!,
                                         asrModel: "", mtModel: model), token: "")
    }
    static func chat(_ content: String, finish: String = "stop") -> Reply {
        Reply(body: try! JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content], "finish_reason": finish]],
                                                                 "usage": ["prompt_tokens": 9, "completion_tokens": 3]]))
    }
    static func user(_ request: [String: Any]) -> String { ((request["messages"] as? [[String: Any]])?.last?["content"] as? String) ?? "" }

    private func receive(_ connection: NWConnection, _ data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] chunk, _, done, error in
            guard let self, error == nil else { connection.cancel(); return }
            var data = data + (chunk ?? Data())
            if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: data[..<end.lowerBound], as: UTF8.self).lowercased()
                let length = head.components(separatedBy: "content-length: ").dropFirst().first.flatMap { Int($0.prefix(while: \.isNumber)) } ?? 0
                if data.count - end.upperBound >= length {
                    let body = data[end.upperBound..<end.upperBound + length]
                    data = Data()
                    let request = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
                    let index = self.lock.withLock { () -> Int in
                        self.bodies.append(request); self.running += 1; self.peak = max(self.peak, self.running)
                        return self.bodies.count - 1
                    }
                    let reply = self.answer(request, index)
                    self.lock.withLock { self.running -= 1 }
                    var text = "HTTP/1.1 \(reply.status) Reply\r\nContent-Length: \(reply.body.count)\r\n"
                    for (name, value) in reply.headers { text += "\(name): \(value)\r\n" }
                    connection.send(content: Data((text + "\r\n").utf8) + reply.body, completion: .contentProcessed { _ in })
                }
            }
            if done { connection.cancel() } else { self.receive(connection, data) }
        }
    }
}

final class EndpointTuningTests: XCTestCase {
    private func profile(_ address: String, pin: String? = nil) -> RemoteProfile {
        RemoteProfile(id: UUID(), name: "Example", baseURL: URL(string: address)!, asrModel: "", mtModel: "model", pin: pin)
    }

    func testExposureNamesOutsideServices() {
        for (address, expected) in [("http://localhost:11434/v1", EndpointExposure.thisMac), ("https://127.0.0.1:1/v1", .thisMac), ("https://192.168.1.4/v1", .network),
                                    ("https://172.20.0.2/v1", .network), ("https://172.40.0.2/v1", .thirdParty), ("https://studio.local/v1", .network),
                                    ("https://api.openai.com/v1", .thirdParty), ("https://10.example.com/v1", .thirdParty), ("https://fdic.example/v1", .thirdParty)] {
            XCTAssertEqual(profile(address).exposure, expected, address)
        }
        XCTAssertEqual(profile("https://203.0.113.4/v1", pin: "abc").exposure, .network, "a paired Mac belongs to the user")
    }

    func testReasoningIsOffWhereTheServiceAllowsIt() throws {
        let suite = "patter-tuning-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let openAI = profile("https://api.openai.com/v1")
        XCTAssertEqual(RequestTuning.ladder(for: openAI).first?["reasoning_effort"] as? String, "none")
        XCTAssertNotNil(RequestTuning.ladder(for: profile("https://api.deepseek.com/v1")).first?["thinking"])
        XCTAssertEqual(RequestTuning.ladder(for: profile("https://notopenai.com/v1")).count, 1)
        XCTAssertEqual(RequestTuning.step(for: openAI, defaults: defaults), 0)
        RequestTuning.remember(2, for: openAI, defaults: defaults)
        XCTAssertEqual(RequestTuning.step(for: openAI, defaults: defaults), 2)
        XCTAssertEqual(RequestTuning.step(for: profile("https://api.openai.com/v1"), defaults: defaults), 0, "each profile learns for itself")
    }

    func testBatchesAreBoundedAndDecodedStrictly() {
        XCTAssertEqual(TranslationBatch.groups(Array(repeating: "a", count: 40)), [0..<16, 16..<32, 32..<40])
        XCTAssertEqual(TranslationBatch.groups([String(repeating: "a", count: 5_000), "b", "c"]), [0..<1, 1..<3])
        XCTAssertEqual(TranslationBatch.groups([]), [])
        XCTAssertEqual(TranslationBatch.decode("```json\n[\"一\", \"二\\n三\"]\n```", count: 2), ["一", "二\n三"])
        for reply in ["[\"一\"]", "[\"一\", \" \"]", "[\"一\", 2]", "一二", "]["] { XCTAssertNil(TranslationBatch.decode(reply, count: 2), reply) }
    }

    func testStreamSurvivesArbitraryChunkBoundaries() {
        let stream = "data: {\"choices\":[{\"delta\":{\"content\":\"图书\"}}]}\n\n: keep-alive\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"馆\"},\"finish_reason\":\"stop\"}]}\r\n\r\ndata: {\"choices\":[],\"usage\":{\"prompt_tokens\":4,\"completion_tokens\":2}}\n\ndata: [DONE]\n\n"
        for size in [1, 3, 7, 1_000] {
            var parser = ChatStreamParser()
            let bytes = Array(stream.utf8)
            for start in stride(from: 0, to: bytes.count, by: size) { _ = parser.append(Data(bytes[start..<min(start + size, bytes.count)])) }
            XCTAssertEqual(parser.text, "图书馆")
            XCTAssertEqual(parser.finishReason, "stop")
            XCTAssertEqual(TokenUsage(reported: parser.usage)?.input, 4)
        }
        var unterminated = ChatStreamParser()
        _ = unterminated.append(Data("data: {\"choices\":[{\"delta\":{\"content\":\"尾行\"},\"finish_reason\":\"stop\"}]}".utf8))
        XCTAssertEqual(unterminated.text, "")
        XCTAssertTrue(unterminated.finish())
        XCTAssertEqual(unterminated.text, "尾行")
        XCTAssertEqual(unterminated.finishReason, "stop")
    }

    func testGateBacksOffAndRecovers() async throws {
        let gate = RequestGate(limit: 4)
        await gate.throttled()
        var limit = await gate.limit
        XCTAssertEqual(limit, 2)
        for _ in 0..<3 { await gate.throttled() }
        limit = await gate.limit
        XCTAssertEqual(limit, 1)
        try await gate.enter()
        let blocked = Task { try await gate.enter() }
        try await Task.sleep(for: .milliseconds(30))
        blocked.cancel()
        do { try await blocked.value; XCTFail("entered a full gate") } catch is CancellationError {}
        await gate.leave()
        let active = await gate.active
        XCTAssertEqual(active, 0)
        for _ in 0..<100 { await gate.succeeded() }
        limit = await gate.limit
        XCTAssertEqual(limit, 4)
    }

    func testPageGoesOutInBatchesAndKeepsSpacing() async throws {
        let server = try await MockEndpoint { request, _ in
            Thread.sleep(forTimeInterval: 0.05)
            let texts = try! JSONSerialization.jsonObject(with: Data(MockEndpoint.user(request).utf8)) as! [String]
            return MockEndpoint.chat(String(decoding: try! JSONSerialization.data(withJSONObject: texts.map { "T:" + $0 }), as: UTF8.self))
        }
        let texts = (0..<40).map { " line \($0)\n" } + ["  ", "图书馆准备开门，读者可以借书。"]
        let output = try await server.endpoint().translateBatch(texts, to: "zh-Hans")
        XCTAssertEqual(output, (0..<40).map { " T:line \($0)\n" } + ["  ", "图书馆准备开门，读者可以借书。"])
        XCTAssertEqual(server.requests.count, 3)
        XCTAssertGreaterThan(server.mostAtOnce, 1)
        XCTAssertLessThanOrEqual(server.mostAtOnce, 2)
    }

    func testMalformedBatchFallsBackToSinglePassages() async throws {
        let server = try await MockEndpoint { request, _ in
            let user = MockEndpoint.user(request)
            return user.hasPrefix("[") ? MockEndpoint.chat("[\"only one\"]") : MockEndpoint.chat("T:" + user)
        }
        let output = try await server.endpoint().translateBatch(["one", "two"], to: "French")
        XCTAssertEqual(output, ["T:one", "T:two"])
        XCTAssertEqual(server.requests.count, 3)
    }

    func testThrottlingWaitsAsAskedAndNarrowsTheGate() async throws {
        let server = try await MockEndpoint { request, index in
            index == 0 ? .init(status: 429, headers: ["Retry-After": "1"]) : MockEndpoint.chat("Bonjour")
        }
        let endpoint = try server.endpoint(), began = ContinuousClock.now
        let output = try await endpoint.translate("Hello there", to: "French", queued: true)
        XCTAssertEqual(output, "Bonjour")
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - began, .milliseconds(950))
        let limit = await endpoint.gate.limit
        XCTAssertEqual(limit, 1)
    }

    func testStreamingReportsProgressAndFallsBackWhenRefused() async throws {
        let server = try await MockEndpoint { request, _ in
            guard request["stream"] as? Bool == true else { return MockEndpoint.chat("Bonjour à tous") }
            if request["model"] as? String == "refuses" { return .init(status: 400) }
            let parts = ["Bon", "jour"].map { "data: {\"choices\":[{\"delta\":{\"content\":\"\($0)\"}}]}\n\n" }.joined()
            return .init(headers: ["Content-Type": "text/event-stream"], body: Data((parts + "data: [DONE]\n\n").utf8))
        }
        let lock = NSLock()
        nonisolated(unsafe) var seen: [String] = []
        let streamed = try await server.endpoint().translate("Hello there", to: "French") { text in lock.withLock { seen.append(text) } }
        XCTAssertEqual(streamed, "Bonjour")
        XCTAssertEqual(lock.withLock { seen.last }, "Bonjour")
        let plain = try await server.endpoint(model: "refuses").translate("Hello there", to: "French") { _ in }
        XCTAssertEqual(plain, "Bonjour à tous")
    }

    /// Connect, try the model once, then hand it over. A model that fails is only used when asked again.
    @MainActor func testSettingUpAServiceTriesTheModelBeforeUsingIt() async throws {
        for works in [true, false] {
            let server = try await MockEndpoint { request, _ in
                if request["messages"] == nil { return .init(body: Data(#"{"data":[{"id":"small"},{"id":"large"}]}"#.utf8)) }
                return works ? MockEndpoint.chat("图书馆开着。") : .init(status: 404, body: Data(#"{"error":{"message":"no such model"}}"#.utf8))
            }
            let address = try server.endpoint().profile.baseURL.absoluteString
            var saved: [(RemoteProfile, String)] = []
            let sheet = OnlineModelSheet(start: .new(.preset(EndpointPreset(name: "Mock", address: address))), kind: "mt", running: false, model: "small") { saved.append(($0, $1)) }
            let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 480, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: sheet)
            window.orderBack(nil)
            defer { window.close() }
            func wait(_ done: () -> Bool) async throws { for _ in 0..<250 where !done() { try await Task.sleep(for: .milliseconds(20)) } }
            func pressReturn() {
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                             context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
                _ = window.performKeyEquivalent(with: event)
            }
            try await wait { server.requests.count == 1 }
            XCTAssertEqual(server.requests.count, 1, "a server on this Mac connects by itself")
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertTrue(saved.isEmpty)
            pressReturn()
            try await wait { server.requests.count >= 2 && (!works || !saved.isEmpty) }
            XCTAssertEqual(server.requests.last?["model"] as? String, "small")
            if !works {
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertTrue(saved.isEmpty, "a failed try doesn't switch")
                let tried = server.requests.count
                pressReturn()
                try await wait { !saved.isEmpty }
                XCTAssertEqual(server.requests.count, tried)
            }
            XCTAssertEqual(saved.count, 1)
            XCTAssertEqual(saved.first?.0.mtModel, "small")
            XCTAssertEqual(saved.first?.0.asrModel, "")
            XCTAssertEqual(saved.first?.1, "mt")
        }
    }
}
