import XCTest
@testable import Patter

/// No network access or credentials. Exercise URLSession.AsyncBytes, streaming,
/// fallback routes and OCR envelopes with a test-only URL protocol.
private final class FixtureTransport: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.host == "fixture.invalid" || url.absoluteString == YouTubeConnection.endpoint else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        func send(_ value: String, mime: String = "application/json", status: Int = 200) {
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": mime + "; charset=utf-8"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let bytes = Data(value.utf8)
            for start in stride(from: 0, to: bytes.count, by: 7) {
                client?.urlProtocol(self, didLoad: bytes[start..<min(start + 7, bytes.count)])
            }
            client?.urlProtocolDidFinishLoading(self)
        }
        func stream(_ lines: [String]) { send(lines.map { "data: " + $0 + "\r\n\r\n" }.joined(), mime: "text/event-stream") }
        switch url.path {
        case "/v1beta/interactions":
            guard request.httpMethod == "POST", request.value(forHTTPHeaderField: "x-goog-api-key") == "test",
                  request.value(forHTTPHeaderField: "Authorization") == nil else { send("", status: 403); return }
            send(#"{"status":"completed","steps":[{"type":"thought","content":[{"type":"text","text":"0:15 omit"}]},{"type":"model_output","content":[{"type":"text","text":"WEBVTT\n\n00:00:01.000 --> 00:00:04.500\nThe library opens on Friday.\n\n00:00:05.000 --> 00:00:08.000\nOur train leaves at noon."}]}]}"#)
        case "/v1/models":
            send(#"{"data":[{"id":"vision"},{"id":"speech"}]}"#)
        case "/v1/chat/completions":
            stream([#"{"choices":[{"delta":{"content":"海"}}]}"#,
                    #"{"choices":[{"delta":{"content":"风"},"finish_reason":"stop"}]}"#, "[DONE]"])
        case "/v1/responses":
            stream([#"{"type":"response.output_text.delta","delta":"海"}"#,
                    #"{"type":"response.output_text.delta","delta":"风"}"#, #"{"type":"response.completed"}"#])
        case "/v1/messages":
            guard request.value(forHTTPHeaderField: "anthropic-version") != nil else { send("", status: 400); return }
            stream([#"{"type":"content_block_delta","delta":{"type":"text_delta","text":"海"}}"#,
                    #"{"type":"content_block_delta","delta":{"type":"text_delta","text":"风"}}"#,
                    #"{"type":"message_stop"}"#])
        case "/short/chat/completions":
            stream([#"{"choices":[{"delta":{"content":"unfinished"}}]}"#])
        case "/denied/chat/completions":
            send("Do not display response bodies or user input", status: 403)
        case "/retry/chat/completions":
            send("Unsupported endpoint", status: 404)
        case "/retry/responses":
            send(#"{"output":[{"content":[{"type":"output_text","text":"{\"translation\":\"海风\"}"}]}]}"#)
        case "/vision":
            send(#"{"output":{"choices":[{"message":{"content":[{"ocr_result":{"words_info":[{"text":"Menu","location":[10,15,90,15,90,36,10,36]}]}}]}}]}}"#)
        default:
            send("unexpected URL", status: 500)
        }
    }
    override func stopLoading() {}
}

@MainActor private final class FixtureAuthorization: SharingAuthorizing {
    var refuse = false
    var granted: [SharingConsent.Payload] = []
    func require(_ kind: SharingConsent.Payload, at url: URL) throws {
        guard !refuse, url.host == "fixture.invalid" || url.absoluteString == YouTubeConnection.endpoint else { throw URLError(.cancelled) }
        granted.append(kind)
    }
    func revoke() { granted = []; refuse = true }
}

@MainActor final class ProviderTests: XCTestCase {
    private let auth = FixtureAuthorization()
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureTransport.self]
        return URLSession(configuration: config)
    }()

    private func provider(_ path: String = "v1", format: ServiceFormat = .chat) -> ModelService {
        let profile = Connection(endpoint: "https://fixture.invalid/" + path, model: "demo", format: format)
        return ModelService(connection: profile, consent: auth, session: session)
    }

    func testTranscriptionSendsOnlyCanonicalPublicLinkWithConsent() async throws {
        let video = try YouTubeVideo("https://youtu.be/abcdefghijk?si=remove&t=17")
        let profile = YouTubeConnection(key: "test")
        XCTAssertThrowsError(try YouTubeConnection().request(for: video, language: .english))
        let request = try profile.request(for: video, language: .english)
        let body = try XCTUnwrap(request.httpBody)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? Object)
        let inputs = try XCTUnwrap(fields["input"] as? [Object])
        XCTAssertEqual(inputs.last?["type"] as? String, "video")
        XCTAssertEqual(inputs.last?["uri"] as? String, "https://www.youtube.com/watch?v=abcdefghijk")
        XCTAssertEqual(fields["store"] as? Bool, false)
        let cues = try await ModelService.transcribe(video, language: .english, using: profile, consent: auth, session: session)
        XCTAssertEqual(auth.granted, [.videoLink])
        XCTAssertEqual(cues.map(\.text), ["The library opens on Friday.", "Our train leaves at noon."])
        XCTAssertEqual(cues.map(\.start), [1, 5])
        XCTAssertEqual(cues.map(\.end), [4.5, 8])
        XCTAssertThrowsError(try YouTubeConnection.cues(["status": "incomplete"]))
        XCTAssertThrowsError(try YouTubeConnection.cues(["status": "completed", "steps": []]))
        auth.revoke()
        do {
            _ = try await ModelService.transcribe(video, language: .english, using: profile, consent: auth, session: session)
            XCTFail("Sent a video link without consent")
        } catch { XCTAssertEqual((error as? URLError)?.code, .cancelled) }
    }

    func testStreamingTextAndImagesAcrossFormats() async throws {
        for format in ServiceFormat.allCases {
            let api = provider(format: format)
            var steps: [String] = []
            let value = try await api.generate("Translate the text in this image", image: Data([0, 1])) { steps.append($0) }
            XCTAssertEqual(value, "海风")
            XCTAssertEqual(steps, ["海", "海风"])
            let plain = try await api.generate("Sea breeze") { _ in }
            XCTAssertEqual(plain, value)
        }
        XCTAssertEqual(auth.granted, [.image, .text, .image, .text, .image, .text])
    }

    func testModelListBoundingBoxesAndAlternateRoute() async throws {
        let values = try await provider().models()
        XCTAssertEqual(values, ["speech", "vision"])
        let blocks = try await provider("vision").qwenOCR(Data([0]))
        let line = try XCTUnwrap(PhotoLine.provider(try XCTUnwrap(blocks.first), size: CGSize(width: 100, height: 100)))
        XCTAssertEqual(line.source, "Menu")
        XCTAssertEqual(try XCTUnwrap(line.bounds).midX, 0.5, accuracy: 0.001)
        let result = try await provider("retry").translate("Sea breeze", pair: .init(from: .english, to: .chinese), structured: true)
        XCTAssertEqual(result, "海风")
        XCTAssertEqual(auth.granted, [.credentials, .image, .text, .text])
    }

    func testDeclinedAndIncompleteResponsesCannotBecomeResults() async throws {
        do { _ = try await provider("short").generate("short") { _ in }; XCTFail("Accepted interrupted SSE") }
        catch { XCTAssertTrue(error is PatterError) }
        do { _ = try await provider("denied").generate("private"); XCTFail("Accepted HTTP 403") }
        catch {
            XCTAssertEqual((error as? HTTPFailure)?.status, 403)
            XCTAssertFalse(error.localizedDescription.contains("Do not display"))
        }
        auth.revoke()
        do { _ = try await provider().models(); XCTFail("Loaded models without approval") }
        catch { XCTAssertEqual((error as? URLError)?.code, .cancelled) }
        XCTAssertTrue(auth.granted.isEmpty)
    }
}
