import AppKit
import CaptureKit
import CryptoKit
import ScreenCaptureKit
import SwiftUI
import Vision
import ImageIO

struct ScreenText: Identifiable {
    let id: Int
    let text: String
    let bounds: CGRect   // Vision coordinates, normalized with a bottom-left origin.
    var translation: String?
    var lineCount = 1
}

enum ScreenReader {
    struct Observation {
        let text: String
        let confidence: Float
        let bounds: CGRect
    }

    static func recognize(_ image: CGImage) async throws -> [ScreenText] {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.automaticallyDetectsLanguage = true
            request.usesLanguageCorrection = true
            try VNImageRequestHandler(cgImage: image).perform([request])
            var observations = extractObservations(from: request)
            let suspicious = observations.indices.filter { needsJapaneseRetry(observations[$0].text) }
            if !suspicious.isEmpty,
               (try? request.supportedRecognitionLanguages().contains("ja-JP")) == true {
                try Task.checkCancellation()
                let roi = japaneseRetryROI(for: suspicious.map { observations[$0].bounds })
                let retry = VNRecognizeTextRequest()
                retry.recognitionLevel = .accurate
                retry.automaticallyDetectsLanguage = false
                retry.recognitionLanguages = ["ja-JP"]
                retry.usesLanguageCorrection = true
                retry.regionOfInterest = roi
                try VNImageRequestHandler(cgImage: image).perform([retry])
                let candidates = extractObservations(from: retry, in: roi).filter { $0.confidence >= 0.5 }
                observations = mergeJapaneseRecovery(observations, candidates: candidates)
            }
            let lines = observations.compactMap { $0.confidence >= 0.35 ? ($0.text, $0.bounds) : nil }
            return ScreenTextGeometry.refine(paragraphs(lines), in: image)
        }.value
    }

    private static func extractObservations(from request: VNRecognizeTextRequest,
                                            in roi: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [Observation] {
        (request.results ?? []).compactMap { observation in
            guard let best = observation.topCandidates(1).first,
                  !best.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let local = observation.boundingBox
            let bounds = CGRect(x: roi.minX + local.minX * roi.width,
                                y: roi.minY + local.minY * roi.height,
                                width: local.width * roi.width,
                                height: local.height * roi.height)
            return Observation(text: best.string, confidence: best.confidence, bounds: bounds)
        }
    }

    private static func japaneseRetryROI(for boxes: [CGRect]) -> CGRect {
        let union = boxes.reduce(CGRect.null) { $0.union($1) }
        let padY = max(0.02, boxes.map(\.height).max() ?? 0)
        let minY = max(0, min(0.99, union.minY - padY))
        let maxY = min(1, max(minY + 0.01, union.maxY + padY))
        return CGRect(x: 0, y: minY, width: 1, height: maxY - minY)
    }

    /// Vision's automatic language detection on macOS 14–26 can misclassify Kanji-heavy
    /// Japanese lines as Chinese, turning stripped Hiragana into internal CJK whitespace gaps.
    static func needsJapaneseRetry(_ text: String) -> Bool {
        let scalars = Array(text.unicodeScalars)
        guard scalars.contains(where: isHan) else { return false }
        for i in scalars.indices where isHan(scalars[i]) || isKana(scalars[i]) {
            var j = i + 1
            while j < scalars.count && CharacterSet.whitespaces.contains(scalars[j]) { j += 1 }
            if j > i + 1 && j < scalars.count && (isHan(scalars[j]) || isKana(scalars[j]) || isCJKPunctuation(scalars[j])) {
                return true
            }
        }
        return false
    }

    static func mergeJapaneseRecovery(_ observations: [Observation], candidates: [Observation]) -> [Observation] {
        var merged = observations
        for idx in merged.indices where needsJapaneseRetry(merged[idx].text) {
            let original = merged[idx]
            var bestMatch: Observation?
            var bestOverlap: CGFloat = 0
            for candidate in candidates where candidate.confidence >= 0.5 {
                let vOverlap = min(original.bounds.maxY, candidate.bounds.maxY) - max(original.bounds.minY, candidate.bounds.minY)
                let minH = min(original.bounds.height, candidate.bounds.height)
                guard minH > 0, vOverlap >= 0.5 * minH else { continue }
                let hOverlap = min(original.bounds.maxX, candidate.bounds.maxX) - max(original.bounds.minX, candidate.bounds.minX)
                guard original.bounds.width > 0, hOverlap >= 0.5 * original.bounds.width else { continue }
                let swallowsSibling = merged.indices.contains { other in
                    guard other != idx, merged[other].confidence >= 0.35 else { return false }
                    let sibling = merged[other].bounds
                    let ov = min(sibling.maxY, candidate.bounds.maxY) - max(sibling.minY, candidate.bounds.minY)
                    let oh = min(sibling.maxX, candidate.bounds.maxX) - max(sibling.minX, candidate.bounds.minX)
                    return ov >= 0.5 * min(sibling.height, candidate.bounds.height) && oh >= 0.3 * sibling.width
                }
                guard !swallowsSibling else { continue }
                let area = hOverlap * vOverlap
                if area > bestOverlap {
                    bestOverlap = area
                    bestMatch = candidate
                }
            }
            guard let match = bestMatch,
                  kanaCount(match.text) > kanaCount(original.text),
                  nonSpaceCount(match.text) > nonSpaceCount(original.text),
                  spaceCount(match.text) < spaceCount(original.text),
                  hanOverlapRatio(original: original.text, candidate: match.text) >= 0.6 else { continue }
            merged[idx] = match
        }
        return merged
    }

    private static func isHan(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (0x3400...0x4DBF).contains(value) || (0x4E00...0x9FFF).contains(value)
            || (0xF900...0xFAFF).contains(value) || (0x20000...0x323AF).contains(value)
    }

    private static func isKana(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (0x3040...0x309F).contains(value) || (0x30A0...0x30FF).contains(value) || (0x31F0...0x31FF).contains(value)
    }

    private static func isCJKPunctuation(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        return (0x3001...0x303F).contains(value) || (0xFF01...0xFF1F).contains(value) || value == 0x2026
    }

    private static func nonSpaceCount(_ text: String) -> Int {
        text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }.count
    }

    private static func spaceCount(_ text: String) -> Int {
        text.unicodeScalars.filter { CharacterSet.whitespaces.contains($0) }.count
    }

    private static func kanaCount(_ text: String) -> Int {
        text.unicodeScalars.filter(isKana).count
    }

    private static func hanOverlapRatio(original: String, candidate: String) -> Double {
        let originalHan = original.unicodeScalars.filter(isHan)
        guard !originalHan.isEmpty else { return 0 }
        var pool = [UnicodeScalar: Int]()
        for scalar in candidate.unicodeScalars where isHan(scalar) { pool[scalar, default: 0] += 1 }
        var matched = 0
        for scalar in originalHan where (pool[scalar] ?? 0) > 0 {
            pool[scalar]! -= 1
            matched += 1
        }
        return Double(matched) / Double(originalHan.count)
    }

    /// Rejoin wrapped lines while keeping adjacent columns, complete sentences and short UI labels distinct.
    static func paragraphs(_ observations: [(String, CGRect)]) -> [ScreenText] {
        var blocks = [ScreenText]()
        var lastLines = [CGRect]()
        var nearby = [Int]()
        for (text, box) in readingOrder(observations) {
            var nearest: Int?, nearestGap = CGFloat.infinity
            nearby.removeAll { lastLines[$0].minY - box.maxY > 0.035 }
            for i in nearby.reversed() {
                let previous = lastLines[i]
                let height = max(box.height, previous.height)
                let gap = previous.minY - box.maxY
                let overlap = min(previous.maxX, box.maxX) - max(previous.minX, box.minX)
                guard height > 0, gap >= -0.15 * height, gap <= 0.8 * height, gap < nearestGap,
                      min(box.height, previous.height) >= height * 0.72,
                      abs(previous.minX - box.minX) <= 0.025 || abs(previous.maxX - box.maxX) <= 0.025,
                      overlap >= 0.8 * min(box.width, previous.width), blocks[i].lineCount < 6,
                      blocks[i].text.count >= 12, blocks[i].text.count + text.count <= 750,
                      blocks[i].text.last.map({ !".!?。！？:：".contains($0) }) == true else { continue }
                nearest = i
                nearestGap = gap
            }
            if let i = nearest {
                let prior = blocks[i]
                let tight = prior.text.hasSuffix("-") || (containsCJK(prior.text.last) && containsCJK(text.first))
                blocks[i] = ScreenText(id: prior.id, text: prior.text + (tight ? "" : " ") + text,
                                       bounds: prior.bounds.union(box), lineCount: prior.lineCount + 1)
                lastLines[i] = box
            } else {
                nearby.append(blocks.count)
                blocks.append(ScreenText(id: blocks.count, text: text, bounds: box))
                lastLines.append(box)
            }
        }
        return blocks
    }

    // ICU's first strong directional character also works for short labels
    // and for names preceded by digits or punctuation.
    private static let firstStrong = try! NSRegularExpression(pattern: #"\p{bc=L}|(\p{bc=R}|\p{bc=AL})"#)
    static func readsRightToLeft(_ text: String) -> Bool {
        guard let match = firstStrong.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return false }
        return match.range(at: 1).location != NSNotFound
    }

    private static func readingOrder(_ observations: [(String, CGRect)]) -> [(String, CGRect)] {
        var result = [(String, CGRect)](), row = [(String, CGRect)]()
        func finishRow() {
            guard !row.isEmpty else { return }
            if row.count > 1 {
                let rtl = row.filter { readsRightToLeft($0.0) }.count * 2 > row.count
                row.sort { rtl ? $0.1.maxX > $1.1.maxX : $0.1.minX < $1.1.minX }
            }
            result.append(contentsOf: row)
            row.removeAll(keepingCapacity: true)
        }
        for item in observations.sorted(by: { $0.1.maxY > $1.1.maxY }) {
            if let anchor = row.first?.1,
               abs(anchor.midY - item.1.midY) > 0.4 * min(anchor.height, item.1.height) { finishRow() }
            row.append(item)
        }
        finishRow()
        return result
    }

    private static func containsCJK(_ character: Character?) -> Bool {
        guard let value = character?.unicodeScalars.first?.value else { return false }
        return (0x3040...0x30ff).contains(value) || (0x3400...0x9fff).contains(value) || (0x20000...0x323af).contains(value)
    }

    static func pixelSignature(_ image: CGImage) async -> Data? {
        await Task.detached(priority: .utility) {
            guard let bytes = image.dataProvider?.data else { return nil }
            var hash = SHA256()
            var geometry = [image.width, image.height, image.bytesPerRow, image.bitsPerPixel]
            geometry.withUnsafeMutableBytes { hash.update(bufferPointer: UnsafeRawBufferPointer($0)) }
            hash.update(data: bytes as Data)
            return Data(hash.finalize())
        }.value
    }

    static func displayRect(local: CGRect, height: CGFloat) -> CGRect {
        CGRect(x: local.minX, y: height - local.maxY, width: local.width, height: local.height)
    }

    static func excludes(bundle: String, pid: pid_t, rules: Set<String>) -> Bool {
        let identifier = bundle.lowercased()
        return rules.contains { rule in
            let lower = rule.lowercased()
            return identifier == lower || identifier.hasPrefix(lower + ".") || rule.hasPrefix("pid:\(pid)@")
        }
    }

    struct Scope {
        let filter: SCContentFilter
        let configuration: SCStreamConfiguration
        let identities: [pid_t: String]
    }

    static func scope(screen: NSScreen, local: CGRect, excluded: Set<String>) async throws -> Scope {
        guard CGPreflightScreenCaptureAccess() else {
            throw PatterError(l("Allow screen recording in System Settings to translate the screen.", "请在系统设置中允许屏幕录制，以翻译屏幕文字。"))
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let display = content.displays.first(where: { $0.displayID == id.uint32Value }) else {
            throw PatterError(l("The selected display disconnected.", "所选显示器已断开连接。"))
        }
        let region = displayRect(local: local, height: screen.frame.height)
        let protectedRect = region.offsetBy(dx: display.frame.minX, dy: display.frame.minY)
        var owners = [pid_t: String]()
        func owner(of app: SCRunningApplication) -> String? {
            if let cached = owners[app.processID] { return cached.isEmpty ? nil : cached }
            let identifier = AudioSourceCatalog.owningBundleIdentifier(of: app.processID)
            owners[app.processID] = identifier ?? ""
            return identifier
        }
        func blocked(_ app: SCRunningApplication) -> Bool {
            excludes(bundle: app.bundleIdentifier, pid: app.processID, rules: excluded) ||
                owner(of: app).map { excludes(bundle: $0, pid: app.processID, rules: excluded) } == true
        }
        func verifyRegion(_ snapshot: SCShareableContent) throws {
            guard !excluded.isEmpty else { return }
            for win in snapshot.windows where win.frame.intersects(protectedRect) {
                if let app = win.owningApplication, blocked(app) {
                    throw PatterError(l("An excluded app overlaps this region. Select a different area.", "所选区域包含已排除的应用。请重新框选。"))
                }
                if win.windowLayer == 0, win.owningApplication.flatMap(owner) == nil {
                    throw PatterError(l("A window in this area could not be identified. Select a smaller region.", "无法确认区域内某个窗口的归属，请缩小选区。"))
                }
            }
        }
        try verifyRegion(content)
        let filter: SCContentFilter
        var identities = [pid_t: String]()
        func ownApplication(_ app: SCRunningApplication) -> Bool {
            app.processID == getpid() || Bundle.main.bundleIdentifier.map { app.bundleIdentifier == $0 } == true
        }
        if excluded.isEmpty {
            let own = content.applications.filter(ownApplication)
            filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
        } else {
            let allowed = content.applications.filter { !ownApplication($0) && owner(of: $0) != nil && !blocked($0) }
            for app in allowed { identities[app.processID] = owner(of: app) }
            filter = SCContentFilter(display: display, including: allowed, exceptingWindows: [])
        }
        let config = SCStreamConfiguration()
        config.sourceRect = region
        let scale = CGFloat(filter.pointPixelScale)
        config.width = max(1, Int((region.width * scale).rounded()))
        config.height = max(1, Int((region.height * scale).rounded()))
        config.showsCursor = false
        config.capturesAudio = false
        return Scope(filter: filter, configuration: config, identities: identities)
    }

    static func screenshot(screen: NSScreen, local: CGRect, excluded: Set<String>) async throws -> CGImage {
        let scope = try await Self.scope(screen: screen, local: local, excluded: excluded)
        let image = try await SCScreenshotManager.captureImage(contentFilter: scope.filter, configuration: scope.configuration)
        if !excluded.isEmpty { _ = try await Self.scope(screen: screen, local: local, excluded: excluded) }
        return image
    }
}

@MainActor
final class ScreenTranslation: ObservableObject {
    @Published private(set) var lines: [ScreenText] = []
    @Published private(set) var busy = false
    @Published private(set) var status = ""
    @Published private(set) var watching = false
    @Published private(set) var needsRecordingPermission = false
    @Published private(set) var needsAccessibilityPermission = false
    let selectionSource = SelectionSource()
    @Published var showOverlay = true
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var selector: RegionSelector?
    private var overlay: NSPanel?
    private var activeFrame: CGRect?
    private var feed: ScreenFrameFeed?
    private var policyTask: Task<Void, Never>?

    private final class UnconstrainedOverlayPanel: NSPanel {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private func clear() {
        generation = UUID()
        task?.cancel()
        task = nil
        policyTask?.cancel()
        policyTask = nil
        feed?.stop()
        feed = nil
        selector?.dismiss()
        selector = nil
        overlay?.orderOut(nil)
        overlay = nil
        activeFrame = nil
        busy = false
        watching = false
        needsRecordingPermission = false
        needsAccessibilityPermission = false
        lines = []
        status = ""
    }
    func stop() { clear() }
    func hideOverlay() { overlay?.orderOut(nil); overlay = nil }
    func syncOverlayVisibility() {
        if showOverlay, let frame = activeFrame, !lines.isEmpty {
            present(frame: frame)
        } else {
            hideOverlay()
        }
    }

    func readSelectedText(target: String, state: AppState, onResult: (() -> Void)? = nil) {
        clear()
        let token = generation
        busy = true
        status = l("Reading selected text…", "正在读取选中文字…")
        task = Task {
            do {
                let selection = try await selectionSource.read(excluded: state.blocked)
                try Task.checkCancellation()
                try SelectionPolicy.checkSource(bundle: selection.source, pid: selection.pid, excluded: state.blocked)
                status = l("Translating…", "正在翻译…")
                let translation = try await TextTranslationService.shared.translate(selection.text, to: target, source: selection.source)
                try Task.checkCancellation()
                guard token == generation else { return }
                lines = [ScreenText(id: 0, text: selection.text, bounds: .zero, translation: translation)]
                status = ""
            } catch {
                guard token == generation else { return }
                if case SelectionIssue.permission = error { needsAccessibilityPermission = true }
                status = error.localizedDescription
            }
            guard token == generation else { return }
            busy = false; task = nil; onResult?()
        }
    }

    func openImage(target: String, state: AppState) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        readImage(url: url, target: target, state: state)
    }

    func readImage(url: URL, target: String, state: AppState) {
        clear()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 5120
              ] as CFDictionary) else {
            status = l("The image could not be opened.", "无法打开这张图片。")
            return
        }
        run(repeatCapture: false, frame: nil, cacheScope: target,
            translate: { try await state.translateText($0, to: target) },
            translateBatch: { try await state.translateTextBatch($0, to: target) }) { image }
    }

    func capture(area: Bool, continuous: Bool, displayID: UInt32?, target: String, state: AppState,
                 onProblem: (() -> Void)? = nil) {
        clear()
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            needsRecordingPermission = true
            status = l("Screen recording permission is required. Enable Patter in Privacy & Security and reopen the app.", "需要屏幕录制权限。请在「隐私与安全性」中允许 Patter，再重新打开应用。")
            onProblem?()
            return
        }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        func begin(_ local: CGRect) {
            let frame = local.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)
            run(repeatCapture: continuous, frame: frame, cacheScope: target, onProblem: onProblem,
                translate: { try await state.translateText($0, to: target) },
                translateBatch: { try await state.translateTextBatch($0, to: target) }) {
                if continuous {
                    return try await self.nextFrame(screen: screen, local: local, excluded: state.blocked)
                }
                return try await ScreenReader.screenshot(screen: screen, local: local, excluded: state.blocked)
            }
        }
        if area {
            let selector = RegionSelector(screen: screen)
            self.selector = selector
            selector.pick { [weak self] rect in
                self?.selector = nil
                if let rect { begin(rect) }
            }
        } else { begin(CGRect(origin: .zero, size: screen.frame.size)) }
    }

    private func nextFrame(screen: NSScreen, local: CGRect, excluded: Set<String>) async throws -> CGImage {
        if let feed {
            return try await feed.next()
        }
        let token = generation
        let originalFrame = screen.frame
        let originalScale = screen.backingScaleFactor
        let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let scope = try await ScreenReader.scope(screen: screen, local: local, excluded: excluded)
        try Task.checkCancellation()
        let stream = ScreenFrameFeed()
        feed = stream
        try await stream.start(filter: scope.filter, configuration: scope.configuration)
        try Task.checkCancellation()
        policyTask = Task { [weak self] in
            var identities = scope.identities
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(1))
                    guard CGPreflightScreenCaptureAccess(),
                          NSScreen.screens.contains(where: {
                              $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber == displayID
                                && $0.frame == originalFrame && $0.backingScaleFactor == originalScale
                          }) else {
                        throw PatterError(l("The display or its recording permission changed.", "显示器或屏幕录制权限已变更。"))
                    }
                    if !excluded.isEmpty {
                        let updated = try await ScreenReader.scope(screen: screen, local: local, excluded: excluded)
                        try Task.checkCancellation()
                        if updated.identities != identities {
                            try await stream.update(filter: updated.filter)
                            identities = updated.identities
                        }
                    }
                }
            } catch {
                guard !Task.isCancelled, let self, token == self.generation else { return }
                self.clear()
                self.status = error.localizedDescription
            }
        }
        return try await stream.next()
    }

    func run(repeatCapture: Bool, frame: CGRect?, cacheScope: String = "", onProblem: (() -> Void)? = nil,
             translate: @escaping @MainActor (String) async throws -> String,
             translateBatch: (@MainActor ([String]) async throws -> [String])? = nil,
             capture: @escaping @MainActor () async throws -> CGImage) {
        clear()
        let token = generation
        activeFrame = frame
        busy = true
        watching = repeatCapture
        status = l("Reading text…", "正在识别文字…")
        task = Task {
            var previous: Data?
            let cache = NSCache<NSString, NSString>()
            cache.countLimit = 512
            cache.totalCostLimit = 1 << 20
            do {
                repeat {
                    try Task.checkCancellation()
                    let image = try await capture()
                    try Task.checkCancellation()
                    let signature = repeatCapture ? await ScreenReader.pixelSignature(image) : nil
                    try Task.checkCancellation()
                    if let previous, previous == signature { continue }
                    previous = signature
                    var recognized = try await ScreenReader.recognize(image)
                    try Task.checkCancellation()
                    var pending = [String]()
                    var positions = [String: [Int]]()
                    for index in recognized.indices {
                        let text = recognized[index].text
                        let cacheKey = "\(cacheScope)\0\(text)" as NSString
                        if let saved = cache.object(forKey: cacheKey) {
                            recognized[index].translation = saved as String
                        } else {
                            if positions[text] == nil { pending.append(text) }
                            positions[text, default: []].append(index)
                        }
                    }

                    // Publish moved blocks with their cached translations already in place.
                    lines = recognized
                    if let frame, showOverlay, !lines.isEmpty { present(frame: frame) }
                    else { hideOverlay() }
                    if !pending.isEmpty { status = l("Translating…", "正在翻译…") }
                    let batchSize = translateBatch == nil ? 1 : 8
                    for cursor in stride(from: 0, to: pending.count, by: batchSize) {
                        try Task.checkCancellation()
                        let texts = Array(pending[cursor..<min(cursor + batchSize, pending.count)])
                        let translations: [String]
                        if let translateBatch, texts.count > 1 {
                            translations = try await translateBatch(texts)
                        } else {
                            translations = [try await translate(texts[0])]
                        }
                        try Task.checkCancellation()
                        guard token == generation else { return }
                        guard translations.count == texts.count else {
                            throw PatterError(l("Missing translation.", "缺少译文。"))
                        }
                        for (text, translated) in zip(texts, translations) {
                            let cacheKey = "\(cacheScope)\0\(text)" as NSString
                            cache.setObject(translated as NSString, forKey: cacheKey,
                                            cost: text.utf8.count + translated.utf8.count)
                            for index in positions[text] ?? [] { recognized[index].translation = translated }
                        }
                        lines = recognized
                    }
                    status = lines.isEmpty ? l("No readable text found.", "没有识别到可读文字。") :
                        (repeatCapture ? l("Watching for changes", "正在跟随画面变化") : "")
                    if !repeatCapture && (lines.isEmpty || (frame != nil && !showOverlay)) { onProblem?() }
                } while repeatCapture
            } catch {
                guard token == generation else { return }
                status = error.localizedDescription
                lines = []
                hideOverlay()
                onProblem?()
            }
            guard token == generation else { return }
            busy = false
            watching = false
            policyTask?.cancel()
            policyTask = nil
            feed?.stop()
            feed = nil
            task = nil
        }
    }

    private func present(frame: CGRect) {
        if let overlay {
            if overlay.frame != frame { overlay.setFrame(frame, display: true) }
            return
        }
        let panel = UnconstrainedOverlayPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: ScreenTextOverlay(reader: self))
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
        overlay = panel
    }
}

private struct ScreenTextOverlay: View {
    @ObservedObject var reader: ScreenTranslation
    var body: some View {
        GeometryReader { geo in
            ForEach(reader.lines) { line in
                if let translation = line.translation, translation != line.text {
                    let width = max(42, geo.size.width * line.bounds.width)
                    let height = max(16, geo.size.height * line.bounds.height)
                    Text(translation)
                        .lineLimit(max(2, line.lineCount + 1)).minimumScaleFactor(0.7)
                        .font(.system(size: min(26, max(11, height * 0.78 / CGFloat(line.lineCount))), weight: .medium))
                        .foregroundStyle(.white).padding(.horizontal, 3)
                        .frame(width: width, height: height, alignment: .leading)
                        .environment(\.layoutDirection, ScreenReader.readsRightToLeft(translation) ? .rightToLeft : .leftToRight)
                        .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 3)).clipped()
                        .position(x: geo.size.width * line.bounds.minX + width / 2,
                                  y: geo.size.height * (1 - line.bounds.maxY) + height / 2)
                }
            }
        }
    }
}

@MainActor
private final class RegionSelector {
    private final class SelectionWindow: NSPanel {
        override var canBecomeKey: Bool { true }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }
    private final class Canvas: NSView {
        var anchor: NSPoint?
        var rect: CGRect = .zero
        var done: ((CGRect?) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
        override func mouseDown(with event: NSEvent) { anchor = event.locationInWindow; rect = .zero; needsDisplay = true }
        override func mouseDragged(with event: NSEvent) {
            guard let anchor else { return }
            let p = event.locationInWindow
            rect = CGRect(x: min(p.x, anchor.x), y: min(p.y, anchor.y), width: abs(p.x-anchor.x), height: abs(p.y-anchor.y)).intersection(bounds)
            needsDisplay = true
        }
        override func mouseUp(with event: NSEvent) {
            mouseDragged(with: event)
            done?(rect.width >= 8 && rect.height >= 8 ? rect : nil)
        }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { done?(nil) } else { super.keyDown(with: event) }
        }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.black.withAlphaComponent(0.32).setFill()
            bounds.fill()
            if !rect.isEmpty {
                NSColor.clear.setFill()
                rect.fill(using: .copy)
                NSColor.white.setStroke()
                let path = NSBezierPath(rect: rect); path.lineWidth = 2; path.stroke()
            }
        }
    }
    private let window: SelectionWindow
    private let canvas: Canvas
    init(screen: NSScreen) {
        window = SelectionWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false; window.backgroundColor = .clear; window.hasShadow = false
        canvas = Canvas(frame: CGRect(origin: .zero, size: screen.frame.size))
        window.contentView = canvas
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }
    func pick(_ done: @escaping (CGRect?) -> Void) {
        canvas.done = { [weak self] rect in self?.dismiss(); done(rect) }
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
    }
    func dismiss() { canvas.done = nil; window.orderOut(nil) }
}
