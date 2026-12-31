import AppKit
import CaptureKit
import CryptoKit
import ScreenCaptureKit
import SwiftUI
import Vision
import ImageIO

extension ScreenReader {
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
        TextTranslationService.prewarm(target: target)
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

    func capture(area: Bool, continuous: Bool, displayID: UInt32?, target: String, state: AppState,
                 onProblem: (() -> Void)? = nil) {
        clear()
        guard SystemPrivacy.screenRecording.requestIfNeeded() else {
            needsRecordingPermission = true
            status = l("Allow \(SystemPrivacy.appName) in Screen & System Audio Recording. If it isn't listed, click + to add it. Restart the app if prompted.",
                       "请在「录屏与系统录音」中允许 \(SystemPrivacy.appName)。若未列出，点「＋」添加，再按系统提示重新打开应用。")
            onProblem?()
            return
        }
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
        }) ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        // Warm the local translation worker concurrently while the user drags the region crosshair
        // or while ScreenCaptureKit + Vision OCR reads the display.
        TextTranslationService.prewarm(target: target)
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
