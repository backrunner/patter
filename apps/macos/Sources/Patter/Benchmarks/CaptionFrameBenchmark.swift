import AppKit
import CoreImage
import ScreenCaptureKit
import Vision

/// Isolated, explicitly invoked QA. Both capture filters are restricted to windows owned by this process.
@available(macOS 14.4, *)
@MainActor enum CaptionFrameBenchmark {
    private struct Marker {
        let name: String
        let spellings: [String]
        let translated: Bool
        func matches(_ value: String) -> Bool {
            let compact = value.lowercased().filter { !$0.isWhitespace }
            return spellings.contains { compact.contains($0) }
        }
    }
    private static let markers = [
        Marker(name: "libraryOriginal", spellings: ["library"], translated: false),
        Marker(name: "trainOriginal", spellings: ["train"], translated: false),
        Marker(name: "libraryTranslation", spellings: ["图书馆","圖書館","星期五","周五","週五"], translated: true),
        Marker(name: "trainTranslation", spellings: ["火车","火車","列车","列車","中午","正午"], translated: true),
    ]

    static func run(_ args: [String]) throws {
        guard args.count == 3 else { throw PatterError("Usage: --caption-frames AUDIO_A AUDIO_B OUTPUT_DIRECTORY") }
        let defaults = UserDefaults.standard
        let previous = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        var options = previous
        options.merge(["inferenceEndpoints.v1": try JSONEncoder().encode(RemoteConfiguration()), "target":"Chinese",
                       "saveTranscripts":false, "understoodLanguages":[], "nativeLanguage":"Chinese", "alternateTarget":"",
                       "captionLines":4, "captionSize":23.0,
                       "captionLayout":"bilingual", "captionOpacity":0.78, "captionSourceLabels":true,
                       "captionCentered":false, "subtitleLight":false, "subtitleTypeface":"system", "subtitleShadow":false]) { _, v in v }
        defaults.setVolatileDomain(options, forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(previous, forName: UserDefaults.argumentDomain) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let files = args.prefix(2).map { URL(fileURLWithPath: $0) }
        let destination = URL(fileURLWithPath: args[2], isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var result: Result<Void, Error>?
        let task = Task {
            do { try await measure(files, destination: destination); result = .success(()) }
            catch { result = .failure(error) }
        }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .seconds(100)
        while result == nil, ContinuousClock.now < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.008)) }
        guard let result else { throw PatterError("Timed out measuring the caption panel.") }
        try result.get()
    }

    private static func scope(_ window: NSWindow, owned: SCShareableContent) throws -> (SCContentFilter, SCStreamConfiguration) {
        guard let selected = owned.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) && $0.owningApplication?.processID == getpid() })
        else { throw PatterError("Patter's fixture window was unavailable.") }
        let filter = SCContentFilter(desktopIndependentWindow: selected)
        let configuration = SCStreamConfiguration()
        configuration.width = Int((filter.contentRect.width * CGFloat(filter.pointPixelScale)).rounded())
        configuration.height = Int((filter.contentRect.height * CGFloat(filter.pointPixelScale)).rounded())
        configuration.capturesAudio = false
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        return (filter, configuration)
    }

    private static func measure(_ files: [URL], destination: URL) async throws {
        let state = AppState()
        defer { state.stopAll(); state.pipeline.shutdown() }
        guard let screen = NSScreen.main,
              let url = Bundle.main.url(forResource: "Coast", withExtension: "jpg"),
              let photo = NSImage(contentsOf: url) else { throw PatterError("Missing fixture display or backdrop.") }
        let size = NSSize(width: min(960, screen.visibleFrame.width - 32), height: min(540, screen.visibleFrame.height - 32))
        let scene = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
        scene.isReleasedWhenClosed = false
        let view = NSImageView(frame: NSRect(origin: .zero, size: size))
        view.image = photo
        view.imageScaling = .scaleAxesIndependently
        scene.contentView = view
        scene.center()
        scene.orderFrontRegardless()
        let width = min(740, size.width - 40)
        let panel = SubtitlePanel.make(frame: NSRect(x: scene.frame.midX - width/2, y: scene.frame.minY + 30, width: width, height: 142), state: state)
        panel.isReleasedWhenClosed = false
        scene.addChildWindow(panel, ordered: .above)
        panel.orderFrontRegardless()
        defer { scene.removeChildWindow(panel); panel.close(); scene.close() }
        try await Task.sleep(for: .milliseconds(280))
        let owned = try await SCShareableContent.currentProcess
        let (filter, config) = try scope(scene, owned: owned)
        config.includeChildWindows = true
        let scale = CGFloat(filter.pointPixelScale)
        let crop = CGRect(x: (panel.frame.minX - scene.frame.minX) * scale, y: (panel.frame.minY - scene.frame.minY) * scale,
                          width: panel.frame.width * scale, height: panel.frame.height * scale)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 6
        let sink = CaptionFrameSink(crop: crop)
        let stream = SCStream(filter: filter, configuration: config, delegate: nil)
        try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
        try await stream.startCapture()
        var stopped = false
        defer { if !stopped { Task { try? await stream.stopCapture() } } }
        try await Task.sleep(for: .milliseconds(250))
        var published: [String:UInt64] = [:]
        state.onCaption = {
            let now = mach_absolute_time()
            for marker in markers where published[marker.name] == nil {
                if state.latest.values.contains(where: { marker.matches(marker.translated ? $0.translation ?? "" : $0.text) }) {
                    published[marker.name] = now
                }
            }
        }
        let start = mach_absolute_time()
        FileHandle.standardError.write(Data(("Target: " + state.target + "\n").utf8))
        state.addFiles(files)
        let until = ContinuousClock.now + .seconds(65)
        // Time the first readable drafts, but inspect the completed bilingual
        // lines as well. Two translated fragments alone cannot pass the run.
        func translatedSources() -> Int {
            Set(state.captions.filter { $0.translation?.isEmpty == false }.map(\.sourceID)).count
        }
        while (published.count < markers.count || translatedSources() < files.count) && ContinuousClock.now < until {
            if let issue = state.issue { throw PatterError(issue) }
            if !state.running && !state.captions.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard translatedSources() == files.count else { throw PatterError("Missing final translation for one or more sources.") }
        guard published.count == markers.count else { throw PatterError("Missing expected terms from two live sources: " + published.keys.sorted().joined(separator: ", ") + " • " + state.captions.map { $0.text + " → " + ($0.translation ?? "(nil)") }.joined(separator: " | ")) }
        try await Task.sleep(for: .milliseconds(250))
        let (sceneFilter, sceneConfig) = try scope(scene, owned: owned)
        sceneConfig.includeChildWindows = true
        let composite = try await SCScreenshotManager.captureImage(contentFilter: sceneFilter, configuration: sceneConfig)
        try await stream.stopCapture()
        stopped = true
        let (frames, overflow) = sink.snapshot()
        guard !overflow, !frames.isEmpty else { throw PatterError("No frames or fixture frame budget exceeded.") }
        let observedScene = try words(in: composite)
        let rawScene = try png(composite)
        var earliest: [String:UInt64] = [:]
        var firstRows = [String:[String]]()
        var lastFrameRows = [String]()
        var matchedRows = [String]()
        var panelDetail: CGImage?
        for frame in frames {
            let rows = try words(in: frame.image)
            let lines = rows.map(\.text)
            for marker in markers where earliest[marker.name] == nil && lines.contains(where: marker.matches) {
                earliest[marker.name] = frame.displayTime
                firstRows[marker.name] = lines
            }
            lastFrameRows = lines
            if fourRows(rows) {
                matchedRows = lines
                panelDetail = frame.image
            }
        }
        guard fourRows(observedScene), let panelDetail else {
            if let last = frames.last { try png(last.image).write(to: destination.appending(path: "caption-crop-diagnostic.png")) }
            try rawScene.write(to: destination.appending(path: "caption-scene-diagnostic.png"))
            throw PatterError("Four distinct bilingual rows were not visible in both captures. Scene OCR: " + observedScene.map(\.text).joined(separator: " | ") + ". Panel OCR: " + lastFrameRows.joined(separator: " | ") + ". Frames: " + String(frames.count))
        }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        func ms(_ delta: Int64) -> Double { Double(delta) * Double(timebase.numer) / Double(timebase.denom) / 1e6 }
        func elapsed(_ a: UInt64, _ b: UInt64) -> Double { (ms(Int64(b) - Int64(a)) * 1000).rounded() / 1000 }
        var times = [[String:Any]]()
        for m in markers {
            guard let callback = published[m.name], let display = earliest[m.name], display >= callback else {
                throw PatterError("Unmatched WindowServer clock or OCR result for " + m.name)
            }
            times.append(["marker":m.name, "appCallbackMs":elapsed(start, callback), "firstReadableWindowFrameMs":elapsed(start, display),
                          "callbackToFrameMs":elapsed(callback, display), "firstFrameOCR":firstRows[m.name] ?? []])
        }
        try png(panelDetail).write(to: destination.appending(path: "caption-panel.png"), options: .atomic)
        try rawScene.write(to: destination.appending(path: "caption-scene.png"), options: .atomic)
        let report: [String:Any] = ["sourceFiles":files.map(\.lastPathComponent), "requestedFPS":60, "completeFrames":frames.count,
                                    "panelPixels":[panelDetail.width, panelDetail.height], "scenePixels":[config.width, config.height], "sceneOCR":observedScene.map(\.text), "measurements":times,
                                    "twoSourcePanelOCR":matchedRows, "modelFolders":["asr","mt"].map { ModelLibrary.selectedURL(for:$0).lastPathComponent }]
        let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted,.sortedKeys])
        try json.write(to: destination.appending(path: "caption-frames.json"), options: .atomic)
    }

    private struct Row {
        let text: String
        let middleY: CGFloat
    }
    private static func fourRows(_ rows: [Row]) -> Bool {
        let y = markers.compactMap { marker in rows.first(where: { marker.matches($0.text) })?.middleY }
        guard y.count == 4 else { return false }
        let sorted = y.sorted()
        return zip(sorted, sorted.dropFirst()).allSatisfy { $1 - $0 > 0.012 }
    }
    private static func words(in image: CGImage) throws -> [Row] {
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans","en-US"]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.008
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { item in
            item.topCandidates(1).first.map { Row(text: $0.string, middleY: item.boundingBox.midY) }
        }
    }
    private static func png(_ image: CGImage) throws -> Data {
        guard let data = NSBitmapImageRep(cgImage:image).representation(using:.png, properties:[:]) else { throw PatterError("Could not encode frame.") }
        return data
    }
}

private final class CaptionFrameSink: NSObject, SCStreamOutput {
    struct Frame { let image: CGImage; let displayTime: UInt64 }
    let queue = DispatchQueue(label: "app.patter.qa.caption-frames", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates:false])
    private let crop: CGRect
    init(crop: CGRect) { self.crop = crop }
    private var frames = [Frame]()
    private var overflow = false

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid, let buffer = sample.imageBuffer,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo:Any]],
              let info = attachments.first, info[.status] as? Int == SCFrameStatus.complete.rawValue,
              let ticks = info[.displayTime] as? UInt64 else { return }
        guard frames.count < 96 else { overflow = true; return }
        let pixels = CIImage(cvPixelBuffer: buffer)
        // Materialize the frame before releasing its pooled IOSurface; OCR runs after audio and capture stop.
        if let image = context.createCGImage(pixels, from: crop.intersection(pixels.extent), format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, deferred: false) {
            frames.append(Frame(image:image, displayTime:ticks))
        }
    }
    func snapshot() -> ([Frame],Bool) { queue.sync { (frames,overflow) } }
}
