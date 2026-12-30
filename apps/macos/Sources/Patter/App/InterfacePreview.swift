import AppKit
import ScreenCaptureKit
import SwiftUI

/// Render Patter's own settings view for layout review without reading the desktop.
@MainActor
enum InterfacePreview {
    /// Keep every window beyond the edge of the screen and never take focus, so a review doesn't
    /// interrupt whoever is using the Mac. Controls are drawn in their inactive colors.
    private static let offscreen = ProcessInfo.processInfo.environment["PATTER_RENDER_OFFSCREEN"] == "1"

    @available(macOS 14.4, *)
    private static func ownWindowScope(_ window: NSWindow) async throws -> (SCContentFilter, SCStreamConfiguration) {
        let id = CGWindowID(window.windowNumber)
        let content = try await SCShareableContent.currentProcess
        guard let owned = content.windows.first(where: { $0.windowID == id && $0.owningApplication?.processID == getpid() }) else {
            throw PatterError("The fixture window is unavailable")
        }
        let filter = SCContentFilter(desktopIndependentWindow: owned)
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = max(1, Int((filter.contentRect.width * scale).rounded()))
        configuration.height = max(1, Int((filter.contentRect.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        return (filter, configuration)
    }

    @available(macOS 14.4, *)
    private static func captureOwnWindow(_ window: NSWindow) async throws -> CGImage {
        let (filter, configuration) = try await ownWindowScope(window)
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    @available(macOS 14.4, *)
    private static func renderOwnWindow(_ window: NSWindow) throws -> CGImage {
        var result: Result<CGImage, Error>?
        let capture = Task {
            do { result = .success(try await captureOwnWindow(window)) }
            catch { result = .failure(error) }
        }
        let deadline = ContinuousClock.now + .seconds(8)
        while result == nil && ContinuousClock.now < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.025)) }
        defer { capture.cancel() }
        guard let result else { throw PatterError("Timed out reading the fixture window") }
        return try result.get()
    }

    static func render(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(offscreen ? .accessory : .regular)
        app.finishLaunching()
        ShortcutConflicts.shared.update()
        let wide = NSSize(width: 880, height: 640)
        var shots: [(String, AppState.Page, NSAppearance.Name, NSSize)] = [
            ("settings-light", .captions, .aqua, wide),
            ("settings-dark", .captions, .darkAqua, wide),
            ("settings-compact", .captions, .aqua, NSSize(width: 665, height: 440)),
            ("settings-privacy-dark", .privacy, .darkAqua, wide),
            ("settings-privacy-compact", .privacy, .aqua, NSSize(width: 665, height: 640))
        ]
        for page in AppState.Page.settings where page != .captions { shots.append(("settings-" + page.rawValue, page, .aqua, wide)) }
        for page in AppState.Page.workspace { shots.append(("window-" + page.rawValue, page, .aqua, wide)) }
        shots.append(("window-translate-compact", .translate, .darkAqua, NSSize(width: 665, height: 620)))
        for (name, appearance) in [("window-documents-open", NSAppearance.Name.aqua), ("window-documents-open-dark", .darkAqua)] {
            shots.append((name, .documents, appearance, wide))
        }
        for (name, page, appearance, size) in shots {
            let state = AppState(initialPage: page)
            if name.contains("documents-open") { openSample(in: state.documentTranslation) }
            if page == .translate { state.quickTranslator.show("The library opens on Friday.", origin: .typed) }
            // The same window the app opens, so toolbar and sidebar glass match.
            let window = ControlWindow.make(size: size, state: state)
            window.appearance = NSAppearance(named: appearance)
            app.appearance = window.appearance
            window.setContentSize(size)
            present(window)
            if !offscreen { app.activate(ignoringOtherApps: true) }
            defer { window.close() }
            settle(app)
            try snapshot(window, to: directory.appending(path: name + ".png"))
        }
        for (name, appearance) in [("shortcut-conflicts-light", NSAppearance.Name.aqua), ("shortcut-conflicts-dark", .darkAqua)] {
            let taken = [ScreenShortcuts.Action.quick, .selection].map { NamedShortcut(combination: $0.standard, name: "Rectangle") }
            try show(ShortcutSettingsView(conflicts: ShortcutConflicts(apps: taken)), appearance, app, to: directory.appending(path: name + ".png"))
        }
        for tab in ModelManagementView.Tab.allCases {
            try show(ModelManagementView(library: ModelLibrary(), running: false, tab: tab), .aqua, app, to: directory.appending(path: "models-\(tab.rawValue).png"))
        }
        try renderModelStates(in: directory, app)
        try renderQuickWindow(in: directory, app)
        try renderUsage(in: directory, app)
        // A popover opens on screen next to its anchor, so off screen a plain window shows the panel.
        if offscreen {
            let state = AppState()
            try show(QuickPanelView(state: state, reader: state.screenTranslation, model: QuickPanelModel()), .aqua, app,
                     to: directory.appending(path: "quick-panel-light.png"))
            return
        }
        // The quick panel opens from the menu bar icon. Here a plain window stands in for
        // the menu bar and sits behind the panel, so its glass samples a neutral backdrop.
        for (name, appearance) in [("quick-panel-light", NSAppearance.Name.aqua), ("quick-panel-dark", .darkAqua)] {
            let state = AppState()
            let backdrop = NSSize(width: 420, height: 760)
            let anchor = NSWindow(contentRect: NSRect(origin: .zero, size: backdrop), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            anchor.isReleasedWhenClosed = false
            anchor.appearance = NSAppearance(named: appearance)
            app.appearance = anchor.appearance
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
            anchor.setFrameOrigin(NSPoint(x: screen.midX - backdrop.width / 2, y: screen.maxY - backdrop.height))
            anchor.orderFrontRegardless()
            let popover = NSPopover()
            popover.animates = false
            let host = NSHostingController(rootView: QuickPanelView(state: state, reader: state.screenTranslation, model: QuickPanelModel()))
            host.sizingOptions = .preferredContentSize
            popover.contentViewController = host
            guard let content = anchor.contentView else { throw PatterError("Could not anchor the quick panel") }
            popover.show(relativeTo: NSRect(x: backdrop.width / 2 - 10, y: backdrop.height - 24, width: 20, height: 24),
                         of: content, preferredEdge: .minY)
            defer { popover.close(); anchor.close() }
            settle(app)
            guard let panel = host.view.window else { throw PatterError("The quick panel did not open") }
            try snapshot(panel, to: directory.appending(path: name + ".png"))
        }
    }

    /// An invented 12-page notice whose first two pages are done.
    private static func openSample(in document: DocumentTranslation) {
        let text = [("Maintenance notice", "检修通知"),
                    ("The north elevator will be out of service from Monday until Friday while the contractor replaces the drive motor.",
                     "北侧电梯将从周一起停运至周五，期间承包商将更换驱动电机。"),
                    ("Please use the south staircase.", "请使用南侧楼梯。"), ("12.50   24.00   36.50", "")]
        document.start("Maintenance notice.pdf", .init(count: 12, read: { page in
            if page > 1 { try await Task.sleep(for: .seconds(60)) }
            return text.enumerated().map { ScreenText(id: $0.offset, text: $0.element.0, bounds: .zero) }
        }, translate: { texts, _ in texts.map { source in text.first { $0.0 == source }?.1 ?? source } }), target: "Chinese")
    }

    private static func present(_ window: NSWindow) {
        guard offscreen else { window.center(); window.makeKeyAndOrderFront(nil); return }
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
    }

    private static func show(_ page: some View, _ appearance: NSAppearance.Name, _ app: NSApplication, to url: URL) throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 690, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        app.appearance = window.appearance
        window.contentView = NSHostingView(rootView: page.background(Color(nsColor: .windowBackgroundColor)))
        present(window)
        defer { window.close() }
        settle(app)
        try snapshot(window, to: url)
    }

    /// Model choices and downloads in fixed states. Nothing is downloaded, and the user's models aren't touched.
    private static func renderModelStates(in directory: URL, _ app: NSApplication) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "patter-models-\(getpid())")
        let gigabyte: Int64 = 1_000_000_000
        func library(_ change: (ModelLibrary) -> Void) -> ModelLibrary { let library = ModelLibrary(directory: folder); change(library); return library }
        let both: Set<String> = ["hy-mt3-18b-4bit", "qwen3-asr-17b"], choices = ["mt": "hy-mt3-18b-4bit", "asr": "qwen3-asr-17b"]
        let busy = ModelDownload(phase: .downloading, received: 1_720_000_000, total: 4_360_000_000, speed: 38_000_000)
        let states: [(String, ModelManagementView.Tab, [String: String], ModelLibrary)] = [
            ("new", .translation, [:], library { _ in }),
            ("choosing", .translation, ["mt": "hy-mt3-7b-8bit"], library { $0.showForPreview(installed: both, selection: choices) }),
            ("downloading", .translation, [:], library { $0.showForPreview(installed: both, selection: choices, downloads: ["hy-mt3-7b-4bit": busy], switching: ["mt": "hy-mt3-7b-4bit"]) }),
            ("problems", .transcription, [:], library { $0.showForPreview(installed: both, selection: choices, partials: ["voxtral-mini-4b-realtime-4bit": gigabyte],
                failures: ["vibevoice-asr-4bit": l("The network connection was lost.", "网络连接已中断。")]) }),
        ]
        let shown = states[1].3
        if let group = shown.groups(for: "asr").first(where: { $0.id == "vibevoice-asr" }), let model = group.variants.last {
            try show(ModelDetailsSheet(model: model, group: group, library: shown, running: false), .aqua, app, to: directory.appending(path: "models-details.png"))
        }
        try show(AddModelSheet(library: shown, token: .constant("example"), onAdded: { _ in }), .aqua, app, to: directory.appending(path: "models-add.png"))
        let cloud = RemoteProfile(name: "OpenAI", baseURL: URL(string: "https://api.openai.com/v1")!, asrModel: "", mtModel: "example-small")
        let studio = RemoteProfile(name: "Studio Mac", baseURL: URL(string: "https://192.168.1.20:8443/v1")!, pin: String(repeating: "0", count: 64))
        let config = RemoteConfiguration(devices: [cloud, studio], stages: StageLocations(asr: nil, mt: cloud.id))
        let hosted = ["example-large", "example-small", "example-small-embedding", "example-transcribe", "example-turbo", "whisper-example"]
        for (suffix, appearance) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
            for (name, tab, place, online) in [("empty", ModelManagementView.Tab.translation, ModelManagementView.Place.online, RemoteConfiguration()),
                                               ("in-use", .translation, .online, config), ("local-side", .translation, .local, config), ("speech", .transcription, .online, config)] {
                try show(ModelManagementView(library: shown, running: false, online: OnlineModels(config: online), tab: tab, place: place, refreshes: false), appearance, app,
                         to: directory.appending(path: "online-\(name)\(suffix).png"))
            }
            let preset = OnlineModelSheet.Service.preset(EndpointPreset.all[0])
            for (name, sheet) in [("choose", OnlineModelSheet(start: .choose, kind: nil, running: false) { _, _ in }),
                                  ("key", OnlineModelSheet(start: .new(preset), kind: "mt", running: false) { _, _ in }),
                                  ("model", OnlineModelSheet(start: .new(preset), kind: "mt", running: false, models: hosted, model: "example-small") { _, _ in }),
                                  ("other", OnlineModelSheet(start: .new(.other), kind: nil, running: false) { _, _ in }),
                                  ("mac", OnlineModelSheet(start: .new(.mac), kind: "asr", running: false) { _, _ in })] {
                try show(sheet, appearance, app, to: directory.appending(path: "online-sheet-\(name)\(suffix).png"))
            }
        }
        for (name, tab, viewed, library) in states {
            for (suffix, appearance) in [("", NSAppearance.Name.aqua), ("-dark", .darkAqua)] {
                try show(ModelManagementView(library: library, running: false, tab: tab, viewed: viewed, refreshes: false), appearance, app,
                         to: directory.appending(path: "models-state-\(name)\(suffix).png"))
            }
        }
    }

    /// The usage page with invented counts in a temporary ledger.
    static func renderUsage(in directory: URL, _ app: NSApplication) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "patter-usage-\(getpid()).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        let ledger = UsageLedger(url: url, recording: true)
        let week = UsageRange.week.interval(containing: Date())
        for day in 0..<7 {
            for (index, (provider, model)) in [("", "hy-mt3-18b-4bit"), ("Example Cloud", "example-small"), ("Studio Mac", "patter-mt")].enumerated() {
                var usage = TokenUsage()
                usage.input = 1_400 + (day * 977 + index * 2_311) % 5_200
                usage.output = 900 + (day * 613 + index * 1_709) % 3_900
                usage.estimated = index != 1
                ledger.record(provider: provider, model: model, usage: usage, at: week.start.addingTimeInterval(Double(day) * 86_400 + 40_000))
            }
        }
        ledger.drain()
        for (name, appearance) in [("usage-light", NSAppearance.Name.aqua), ("usage-dark", .darkAqua)] {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 690, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            app.appearance = window.appearance
            window.contentView = NSHostingView(rootView: UsageView(ledger: ledger))
            present(window)
            defer { window.close() }
            settle(app); settle(app)
            try snapshot(window, to: directory.appending(path: name + ".png"))
        }
    }

    /// The quick window with a finished translation, over a neutral backdrop.
    static func renderQuickWindow(in directory: URL, _ app: NSApplication) throws {
        for (name, appearance) in [("quick-translate-light", NSAppearance.Name.aqua), ("quick-translate-dark", .darkAqua)] {
            let translator = QuickTranslator { text, target, _, _, _ in target == "English" ? "The library opens on Friday." : "图书馆星期五开放。" }
            let window = NSWindow(contentRect: .zero, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            app.appearance = window.appearance
            let host = NSHostingController(rootView: QuickTranslateWindow.makeContent(model: translator, window: .init(), onConnections: {}))
            host.sizingOptions = .preferredContentSize
            window.contentViewController = host
            translator.show("The library opens on Friday.", origin: .clipboard)
            present(window)
            defer { window.close() }
            settle(app)
            try snapshot(window, to: directory.appending(path: name + ".png"))
            let text = "The library opens on Friday."
            let destination = InputDestination(pid: 1, bundle: "example.editor", appName: "Example Document Editor",
                                               mode: .replaceSelection(source: text, axSelection: text), element: nil)
            translator.show(text, origin: .selection(destination.appName), destination: destination)
            settle(app)
            try snapshot(window, to: directory.appending(path: name + "-replace.png"))
            let cursor = InputDestination(pid: 1, bundle: "example.editor", appName: "Example Document Editor",
                                          mode: .insertAtCursor, element: nil, range: CFRange(location: 0, length: 0))
            translator.show(text, origin: .typed, destination: cursor)
            settle(app)
            try snapshot(window, to: directory.appending(path: name + "-insert.png"))
        }
    }

    /// Service AppKit activation and key-window events before capturing control colors.
    private static func settle(_ app: NSApplication) {
        let deadline = Date().addingTimeInterval(0.6)
        while Date() < deadline {
            if let event = app.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            app.updateWindows()
        }
    }

    private static func snapshot(_ window: NSWindow, to url: URL) throws {
        let bitmap: NSBitmapImageRep
        if #available(macOS 14.4, *) {
            bitmap = NSBitmapImageRep(cgImage: try renderOwnWindow(window))
        } else if let view = window.contentView, let rendered = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rendered)
            bitmap = rendered
        } else {
            throw PatterError("Could not render the window")
        }
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw PatterError("Could not encode preview") }
        try png.write(to: url, options: .atomic)
    }

    /// Prints each page as it finishes, then how long the pages took.
    private static func translateDocument(_ url: URL, target: String, state: AppState) throws {
        let document = state.documentTranslation, started = Date()
        document.open(url, target: target, state: state)
        defer { document.close() }
        func write(_ value: some Encodable) throws { FileHandle.standardOutput.write(try JSONEncoder().encode(value) + Data([10])) }
        var printed = 0
        let count = document.pages.count
        while document.busy || printed < count {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            while printed < count, document.pages[printed].isFinished {
                for block in document.pages[printed].blocks {
                    var row = ["text": block.text, "translation": block.translation ?? ""]
                    if count > 1 { row["page"] = String(printed + 1) }
                    try write(row)
                }
                printed += 1
            }
            guard document.busy || printed == count, Date().timeIntervalSince(started) < 180 + 30 * Double(count) else { break }
        }
        guard count > 0, printed == count, document.pages.contains(where: { !$0.blocks.isEmpty }) else {
            throw PatterError(document.status.isEmpty ? "No translated text" : document.status)
        }
        if count > 1 { try write(["pages": count, "milliseconds": Int(Date().timeIntervalSince(started) * 1000)]) }
    }

    static func translateImage(_ path: String, target: String, windowFixture: Bool = false, watchSeconds: Double = 0) throws {
        let defaults = UserDefaults.standard
        let prior = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        if ProcessInfo.processInfo.environment["PATTER_USE_LOCAL_FIXTURE"] == "1" {
            var local = prior
            local["inferenceEndpoints.v1"] = try JSONEncoder().encode(RemoteConfiguration())
            defaults.setVolatileDomain(local, forName: UserDefaults.argumentDomain)
        }
        defer { defaults.setVolatileDomain(prior, forName: UserDefaults.argumentDomain) }
        let state = AppState()
        let reader = state.screenTranslation
        var window: NSWindow?
        var feed: ScreenFrameFeed?
        var captures = 0, requests = 0
        let started = Date()
        if windowFixture {
            guard #available(macOS 14.4, *), let image = NSImage(contentsOfFile: path) else { throw PatterError("The window fixture requires macOS 14.4 and an image") }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.finishLaunching()
            let frame = CGRect(origin: .zero, size: image.size)
            let owned = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            owned.isReleasedWhenClosed = false
            let view = NSImageView(frame: frame)
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            owned.contentView = view
            owned.center()
            owned.orderFrontRegardless()
            window = owned
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            reader.run(repeatCapture: watchSeconds > 0, frame: nil, translate: { text in
                requests += 1
                return try await state.translateText(text, to: target)
            }) {
                let captured: CGImage
                if watchSeconds > 0 {
                    if feed == nil {
                        let (filter, configuration) = try await ownWindowScope(owned)
                        let stream = ScreenFrameFeed()
                        feed = stream
                        try await stream.start(filter: filter, configuration: configuration)
                    }
                    guard let feed else { throw CancellationError() }
                    captured = try await feed.next()
                } else { captured = try await captureOwnWindow(owned) }
                captures += 1
                return captured
            }
        } else {
            try translateDocument(URL(fileURLWithPath: path), target: target, state: state)
            return
        }
        defer { window?.close() }
        defer { feed?.stop() }
        defer { reader.stop() }
        let deadline = Date().addingTimeInterval(watchSeconds > 0 ? watchSeconds : 180)
        while reader.busy && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        guard (!reader.busy || reader.watching), !reader.lines.isEmpty, reader.lines.allSatisfy({ $0.translation != nil }) else {
            throw PatterError(reader.status.isEmpty ? "No translated text" : reader.status)
        }
        if watchSeconds > 0 {
            let stats = ["captures": captures, "translationCalls": requests, "elapsedSeconds": Int(Date().timeIntervalSince(started))]
            FileHandle.standardOutput.write(try JSONEncoder().encode(stats) + Data([10]))
        }
        for line in reader.lines {
            let data = try JSONEncoder().encode(["text": line.text, "translation": line.translation ?? ""])
            FileHandle.standardOutput.write(data + Data([10]))
        }
    }
}
