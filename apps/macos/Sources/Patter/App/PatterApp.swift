import AppKit
import Carbon
import Combine
import SwiftUI

// Track the initial screen point so resizing the content or updating the text
// during a drag cannot change where the user is holding the floating panel.
final class SubtitlePanel: NSPanel {
    static let resetPosition = Notification.Name("app.patter.reset-caption-position")
    private var dragAnchor: (pointer: NSPoint, origin: NSPoint)?

    @MainActor static func make(frame: NSRect, state: AppState) -> SubtitlePanel {
        let panel = SubtitlePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable],
                                  backing: .buffered, defer: false)
        panel.title = l("Patter Captions", "Patter 字幕")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: CaptionView(state: state))
        panel.updateMinimumSize()
        return panel
    }

    // A large custom size can exceed the height of a previously saved panel.
    // Grow only for the chosen font, never for words wrapping during playback.
    func updateMinimumSize() {
        let style = CaptionStyle()
        let line = CaptionMetrics.textHeight(style.size, typeface: style.typeface)
        let minimum = NSSize(width: 260, height: max(65, line + 2 * CaptionMetrics.inset))
        if contentMinSize != minimum { contentMinSize = minimum }
        if frame.height < minimum.height {
            var bounds = frame
            bounds.size.height = minimum.height
            if let screen { bounds.origin.y = min(bounds.minY, screen.visibleFrame.maxY - minimum.height) }
            setFrame(bounds, display: true)
        }
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if !UserDefaults.standard.bool(forKey: "captionPositionLocked"),
               !event.modifierFlags.contains(.control), let view = contentView,
               view.bounds.insetBy(dx: 5, dy: 5).contains(view.convert(event.locationInWindow, from: nil)) {
                dragAnchor = (convertPoint(toScreen: event.locationInWindow), frame.origin)
                return
            }
        case .leftMouseDragged:
            if let anchor = dragAnchor {
                let point = convertPoint(toScreen: event.locationInWindow)
                setFrameOrigin(NSPoint(x: anchor.origin.x + point.x - anchor.pointer.x,
                                       y: anchor.origin.y + point.y - anchor.pointer.y))
                return
            }
        case .leftMouseUp:
            if dragAnchor != nil { dragAnchor = nil; return }
        default: break
        }
        super.sendEvent(event)
    }
}

@main
struct PatterMain {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.dropFirst().first == "--local-inference-service" { LocalInferenceService.run(); return }
        if BrowserNativeHost.runIfRequested(Array(CommandLine.arguments.dropFirst())) { return }
        let command = CommandLine.arguments.dropFirst().first
        if command == "--render-settings" || command == "--translate-image" {
            do {
                let args = Array(CommandLine.arguments.dropFirst(2))
                guard let path = args.first else { throw PatterError("Expected an output directory, image or PDF path") }
                if command == "--render-settings" { try InterfacePreview.render(in: URL(fileURLWithPath: path)) }
                else {
                    guard [3, 4, 5].contains(args.count), args[1] == "--to",
                          args.count == 3 || args[3] == "--test-window" else { throw PatterError("--translate-image IMAGE --to LANGUAGE [--test-window [SECONDS]]") }
                    let seconds = args.count == 5 ? Double(args[4]) : 0
                    guard let seconds, (0...300).contains(seconds) else { throw PatterError("Expected 0–300 seconds") }
                    try InterfacePreview.translateImage(path, target: args[2], windowFixture: args.count >= 4, watchSeconds: seconds)
                }
            } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
            return
        }
        if command == "--caption-frames" {
            do {
                guard #available(macOS 14.4, *) else { throw PatterError("Capturing Patter's own window requires macOS 14.4.") }
                try CaptionFrameBenchmark.run(Array(CommandLine.arguments.dropFirst(2)))
            } catch { FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8)); exit(1) }
            return
        }
        if command == "--replay" || command == "--benchmark-files" {
            do {
                let arguments = Array(CommandLine.arguments.dropFirst(2))
                if command == "--replay" { try Replay.run(arguments) }
                else { try LiveFileBenchmark.run(arguments) }
            }
            catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(1)
            }
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private let state: AppState

    override init() {
        let isInstallerMode = CommandLine.arguments.contains("--install-update")
            || CommandLine.arguments.contains("--install")
            || AppInstaller.isRunningFromDiskImage(Bundle.main.bundleURL)
        self.state = AppState(enableUpdater: !isInstallerMode)
        super.init()
    }
    private(set) var statusItem: NSStatusItem!
    private let quickPanel = QuickPanelModel()
    private lazy var popover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        let host = NSHostingController(rootView: QuickPanelView(state: state, reader: state.screenTranslation, model: quickPanel))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        return popover
    }()
    /// A transient popover closes on the mouse-down that lands on the menu bar icon;
    /// the mouse-up that follows must not open it again.
    private var popoverClosedAt = Date.distantPast
    private var window: NSWindow?
    private var overlay: SubtitlePanel?
    private lazy var screenShortcuts = ScreenShortcuts { [weak self] action in self?.translate(action) }
    private lazy var quickWindow: QuickTranslateWindow = {
        let window = QuickTranslateWindow(model: state.quickTranslator, excluded: { [weak self] in self?.state.blocked ?? [] }) { [weak self] in
            self?.state.page = .connections
            self?.showControls()
        }
        window.onRegion = { [weak self] in self?.quickRegion() }
        return window
    }()
    private let translationFocus = TranslationFocusObserver()
    private let rewriter = TextRewriter()
    private lazy var selectionButton = SelectionButton(excluded: { [weak self] in self?.state.blocked ?? [] }) { [weak self] pid in
        self?.translateSelection(expectedPID: pid)
    }
    private var pasteMonitor: Any?
    private lazy var services = TranslationServices(blocked: { [weak self] in self?.state.blocked ?? [] }, image: { [weak self] image in
        self?.showImage(image)
    }) { [weak self] text in
        self?.translateFromService(text)
    }
    private var selectionTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var activityObservers = Set<AnyCancellable>()
    private var browserActive = false
    private var silenceTimer: Timer?
    private var catalogTimer: Timer?
    private var idleSeconds: Int { UserDefaults.standard.object(forKey: "captionIdleSeconds") as? Int ?? 12 }
    private var lastIdleSeconds = 12
    private var transcriptOnly: Bool {
        get { quickPanel.floatingHidden }
        set { quickPanel.floatingHidden = newValue }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--install-update") {
            Task { await AppInstaller.installPreparedUpdate() }
            return
        }
        if AppInstaller.isRunningFromDiskImage(Bundle.main.bundleURL) || CommandLine.arguments.contains("--install") {
            Task { await AppInstaller.installFromDiskImage() }
            return
        }
        let mainMenu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: l("Check for Updates…", "检查更新…"), action: #selector(checkForUpdates), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: l("Settings…", "设置…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: l("Quit Patter", "退出 Patter"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appEntry = NSMenuItem()
        mainMenu.addItem(appEntry)
        appEntry.submenu = appMenu
        let edit = NSMenu(title: l("Edit", "编辑"))
        for (title, action, key) in [(l("Undo", "撤销"), "undo:", "z"), (l("Cut", "剪切"), "cut:", "x"), (l("Copy", "复制"), "copy:", "c"), (l("Paste", "粘贴"), "paste:", "v"),
                                     (l("Select All", "全选"), "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let editEntry = NSMenuItem()
        mainMenu.addItem(editEntry)
        editEntry.submenu = edit
        let translate = NSMenu(title: l("Translate", "翻译"))
        translate.addItem(withTitle: l("Quick translate…", "快速翻译…"), action: #selector(openQuickTranslate), keyEquivalent: "").target = self
        translate.addItem(withTitle: l("Translate selected region…", "框选翻译…"), action: #selector(quickRegion), keyEquivalent: "").target = self
        translate.addItem(withTitle: l("Translate full display", "全屏快译"), action: #selector(quickDisplay), keyEquivalent: "").target = self
        let translateEntry = NSMenuItem()
        mainMenu.addItem(translateEntry)
        translateEntry.submenu = translate
        NSApp.mainMenu = mainMenu
        UsageLedger.shared.start()
        NSApp.servicesProvider = services
        selectionButton.configure(enabled: UserDefaults.standard.bool(forKey: SelectionButton.enabledKey))
        pasteMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.pasteImageIfNeeded(event) == true ? nil : event
        }
        configureStatusItem()
        browserActive = BrowserCaptureLease.hasOpenSessions
        quickPanel.browserActive = browserActive
        state.screenTranslation.$busy.sink { [weak self] busy in
            self?.updateStatusGlyph(screenActive: busy)
        }.store(in: &activityObservers)
        state.documentTranslation.$working.map { $0 != nil }.removeDuplicates().sink { [weak self] busy in
            self?.updateStatusGlyph(documentActive: busy)
        }.store(in: &activityObservers)
        DistributedNotificationCenter.default().publisher(for: BrowserIntegration.activityNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.browserActive = BrowserCaptureLease.hasOpenSessions
                self?.quickPanel.browserActive = self?.browserActive ?? false
                self?.updateStatusGlyph()
            }.store(in: &activityObservers)
        applyScreenShortcuts()
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyCaptionInteraction()
                self?.selectionButton.configure(enabled: UserDefaults.standard.bool(forKey: SelectionButton.enabledKey))
            }
        })
        observers.append(NotificationCenter.default.addObserver(forName: SubtitlePanel.resetPosition, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resetCaptionPosition() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: ScreenShortcuts.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyScreenShortcuts() }
        })
        observers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
        ) { _ in
            NotificationCenter.default.post(name: ScreenShortcuts.didChange, object: nil)
        })
        state.$automaticCaptions.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.updateStatusGlyph()
        }.store(in: &activityObservers)
        DistributedNotificationCenter.default().publisher(for: BrowserIntegration.tabRequestNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.state.yieldChrome() }.store(in: &activityObservers)
        state.onActivity = { [weak self] active in self?.activity(active) }
        state.onCaption = { [weak self] in self?.captionChanged() }
        state.$page.sink { [weak self] page in self?.refreshVisibleCatalog(page) }.store(in: &activityObservers)
        let work = NSWorkspace.shared.notificationCenter
        state.quickTranslator.$output.map { !$0.isEmpty }.removeDuplicates()
            .combineLatest(state.quickTranslator.$applying, state.$page, state.$blocked)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshTranslationFocus() }.store(in: &activityObservers)
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshTranslationFocus() }.store(in: &activityObservers)
        }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            work.publisher(for: name).receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshTranslationFocus() }.store(in: &activityObservers)
        }
        for notice in [NSWorkspace.willSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(work.addObserver(forName: notice, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.state.suspendCapture()
                    self?.state.screenTranslation.stop()
                    LocalInferencePool.shared.reclaimMemory()
                }
            })
        }
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.state.suspendCapture(); self?.state.screenTranslation.stop() }
        })
        for notice in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(work.addObserver(forName: notice, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resumeAutomaticCaptions() }
            })
        }
        observers.append(DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.state.resumeAutomaticCaptions() }
        })
        resumeAutomaticCaptions()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
            guard !ProcessInfo.processInfo.isLowPowerModeEnabled,
                  ProcessInfo.processInfo.thermalState != .critical else { return }
            TextTranslationService.prewarm(target: TranslationDirection.primary())
        }
        if !UserDefaults.standard.bool(forKey: "openedBefore") || CommandLine.arguments.contains("--show-controls") {
            showControls()
            UserDefaults.standard.set(true, forKey: "openedBefore")
        }
    }

    /// A Mac that wakes to its lock screen waits for the unlock instead.
    private func resumeAutomaticCaptions() {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session?["CGSSessionScreenIsLocked"] as? Bool != true, session?[kCGSessionOnConsoleKey] as? Bool != false else { return }
        state.resumeAutomaticCaptions()
    }

    func configureStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "PatterStatusItem"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClick)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem.button?.setAccessibilityLabel("Patter")
        quickPanel.perform = { [weak self] action in self?.perform(action) }
        activity(false)
    }

    /// A click shows the quick panel; a secondary click shows the menu.
    @objc private func statusClick() {
        let event = NSApp.currentEvent
        let secondary = event?.type == .rightMouseUp || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        guard secondary, let button = statusItem.button else { toggleQuickPanel(); return }
        closeQuickPanel()
        let menu = NSMenu()
        if state.running || state.screenTranslation.busy || BrowserCaptureLease.hasOpenSessions {
            menu.addItem(withTitle: l("Stop all capture", "停止全部采集"), action: #selector(stop), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: l("Quick translate…", "快速翻译…"), action: #selector(openQuickTranslate), keyEquivalent: "").target = self
        menu.addItem(withTitle: l("Translate selection or clipboard", "翻译选中文字或剪贴板"), action: #selector(quickSelection), keyEquivalent: "").target = self
        menu.addItem(withTitle: l("Translate clipboard image", "翻译剪贴板图片"), action: #selector(clipboardImage), keyEquivalent: "").target = self
        menu.addItem(withTitle: l("Select region…", "框选翻译…"), action: #selector(quickRegion), keyEquivalent: "").target = self
        menu.addItem(withTitle: l("Replace selection with its translation", "将选中文字替换为译文"), action: #selector(rewriteSelection), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let automatic = menu.addItem(withTitle: l("Automatic captions", "自动字幕"), action: #selector(toggleAutomaticCaptions), keyEquivalent: "")
        automatic.target = self
        automatic.state = state.automaticCaptions ? .on : .off
        if !state.captionLanes.isEmpty || transcriptOnly {
            let title = transcriptOnly || overlay?.isVisible == false ? l("Show floating captions", "显示字幕浮窗") : l("Show transcript only", "仅在转写记录中显示")
            menu.addItem(withTitle: title, action: #selector(toggleFloatingCaptions), keyEquivalent: "").target = self
        }
        if UserDefaults.standard.bool(forKey: "captionClickThrough") {
            menu.addItem(withTitle: l("Make captions clickable", "恢复浮窗鼠标操作"), action: #selector(restoreCaptionClicks), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: l("Live captions…", "实时字幕…"), action: #selector(showSources), keyEquivalent: "").target = self
        menu.addItem(withTitle: l("Transcript", "转写记录"), action: #selector(showTranscript), keyEquivalent: "").target = self
        menu.addItem(withTitle: l("Screen translation…", "屏幕翻译…"), action: #selector(showScreen), keyEquivalent: "").target = self
        if state.screenTranslation.busy || !state.screenTranslation.lines.isEmpty {
            menu.addItem(withTitle: l("Dismiss screen translation", "关闭屏幕翻译"), action: #selector(stopScreen), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: l("Check for Updates…", "检查更新…"), action: #selector(checkForUpdates), keyEquivalent: "").target = self
        menu.addItem(withTitle: l("Settings…", "设置…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: l("Quit Patter", "退出 Patter"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: button.bounds.minY), in: button)
    }

    var isQuickPanelShown: Bool { popover.isShown }

    private func toggleQuickPanel() {
        if popover.isShown { popover.performClose(nil); return }
        guard Date().timeIntervalSince(popoverClosedAt) > 0.3, let button = statusItem.button else { return }
        TextTranslationService.prewarm(target: TranslationDirection.primary())
        state.refresh()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        button.highlight(true)
    }

    private func closeQuickPanel(animated: Bool = true) {
        guard popover.isShown else { return }
        if animated { popover.performClose(nil) }
        else {
            popover.animates = false
            popover.close()
            popover.animates = true
        }
    }

    func popoverWillClose(_ notification: Notification) {
        popoverClosedAt = Date()
        statusItem?.button?.highlight(false)
    }

    func perform(_ action: QuickPanelAction) {
        switch action {
        case .openSettings:
            closeQuickPanel()
            showSettings()
        case .open(let page):
            closeQuickPanel()
            state.page = page
            showControls()
        case .startCaptions:
            showingMissingModels { state.start() }
        case .automaticCaptions(let enabled):
            showingMissingModels { state.setAutomaticCaptions(enabled) }
        case .floatingCaptions(let visible):
            setFloatingCaptions(visible)
        case .translate(let request):
            // Close first so the panel is not part of the capture.
            closeQuickPanel(animated: false)
            DispatchQueue.main.async { [weak self] in
                self?.translate(request)
            }
        case .dismissScreenTranslation:
            stopScreen()
        case .quit:
            closeQuickPanel(animated: false)
            NSApp.terminate(nil)
        }
    }

    /// Missing models switch to the Models pane; show it there.
    private func showingMissingModels(_ action: () -> Void) {
        let page = state.page
        action()
        guard state.page != page else { return }
        closeQuickPanel()
        showControls()
    }

    @objc private func stop() { state.stopAll(); state.screenTranslation.stop() }
    @objc private func toggleAutomaticCaptions() { perform(.automaticCaptions(!state.automaticCaptions)) }
    @objc private func showTranscript() { state.page = .transcript; showControls() }
    @objc private func restoreCaptionClicks() {
        UserDefaults.standard.set(false, forKey: "captionClickThrough")
        applyCaptionInteraction()
    }
    private func applyCaptionInteraction() {
        overlay?.updateMinimumSize()
        overlay?.ignoresMouseEvents = UserDefaults.standard.bool(forKey: "captionClickThrough")
        if idleSeconds != lastIdleSeconds {
            lastIdleSeconds = idleSeconds
            if !state.active.isEmpty { captionChanged() }
        }
    }
    @objc private func toggleFloatingCaptions() { setFloatingCaptions(overlay?.isVisible != true) }
    private func setFloatingCaptions(_ visible: Bool) {
        transcriptOnly = !visible
        if transcriptOnly { silenceTimer?.invalidate(); overlay?.orderOut(nil) }
        else { captionChanged() }
    }
    private func captionChanged() {
        guard !transcriptOnly, let overlay else { return }
        silenceTimer?.invalidate()
        guard !state.captionLanes.isEmpty else { overlay.orderOut(nil); return }
        if !overlay.isVisible { overlay.orderFrontRegardless() }
        guard idleSeconds > 0 else { return }
        silenceTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(idleSeconds), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.overlay?.orderOut(nil) }
        }
    }
    private func resetCaptionPosition() {
        guard let panel = overlay else {
            NSWindow.removeFrame(usingName: "PatterCaptions")
            return
        }
        guard let frame = (window?.screen ?? panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.minY + 58))
        panel.saveFrame(usingName: "PatterCaptions")
    }
    @objc private func stopScreen() { state.screenTranslation.stop() }
    @objc private func showScreen() { state.page = .screen; showControls() }
    @objc private func quickRegion() { quickTranslate(region: true) }
    @objc private func quickDisplay() { quickTranslate(region: false) }
    private func translate(_ action: ScreenShortcuts.Action) {
        switch action {
        case .quick: toggleQuickTranslate()
        case .selection: quickSelection()
        case .rewrite: rewriteSelection()
        case .region: quickTranslate(region: true)
        case .display: quickTranslate(region: false)
        }
    }
    private func toggleQuickTranslate() {
        if quickWindow.isKeyWindow { quickWindow.close() } else { openQuickTranslate() }
    }
    @objc private func openQuickTranslate() {
        TextTranslationService.prewarm(target: TranslationDirection.primary())
        let yieldFirst = NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
        if !quickWindow.isVisible, state.quickTranslator.origin != .typed {
            state.quickTranslator.clear()
        } else {
            state.quickTranslator.setDestination(nil)
            if !state.quickTranslator.input.isEmpty, !state.quickTranslator.resultReady,
               !state.quickTranslator.pending, !state.quickTranslator.busy { state.quickTranslator.refresh() }
        }
        if !yieldFirst { quickWindow.show(near: nil) }
        selectionTask?.cancel()
        selectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let focus = try? await state.screenTranslation.selectionSource.inspectFocus(
                excluded: state.blocked, yieldIfSelfFrontmost: yieldFirst
            )
            guard !Task.isCancelled else { return }
            state.quickTranslator.setDestination(InputDestination.focused(focus))
            state.quickTranslator.note(accessibility: focus != nil && !SystemPrivacy.accessibility.isAllowed())
            if yieldFirst { quickWindow.show(near: nil) }
            state.quickTranslator.requestFocus()
        }
    }
    private func refreshTranslationFocus() {
        let model = state.quickTranslator
        let pageVisible = state.page == .translate && window?.occlusionState.contains(.visible) == true
        guard !model.output.isEmpty, !model.applying, pageVisible || quickWindow.isOnScreen else {
            translationFocus.stop()
            return
        }
        translationFocus.update(source: state.screenTranslation.selectionSource, model: model, excluded: state.blocked,
                                isKey: quickWindow.isKeyWindow || (pageVisible && window?.isKeyWindow == true))
    }
    @objc private func rewriteSelection() { rewriter.rewrite(state.screenTranslation.selectionSource, excluded: state.blocked) }

    /// Translates text sent through macOS Services, attaching one-click replacement when the source field is editable.
    private func translateFromService(_ text: String) {
        TextTranslationService.prewarm(target: TranslationDirection.primary())
        selectionTask?.cancel()
        let translator = state.quickTranslator
        selectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let focus = try await state.screenTranslation.selectionSource.inspectFocus(excluded: state.blocked)
                guard !Task.isCancelled else { return }
                let destination = InputDestination.focused(focus, matching: text)
                translator.show(text, origin: .selection(focus.name), app: focus.bundle, destination: destination)
                translator.note(accessibility: !SystemPrivacy.accessibility.isAllowed())
                quickWindow.show(near: focus.input?.bounds ?? NSRect(origin: NSEvent.mouseLocation, size: .zero))
            } catch {
                guard !Task.isCancelled else { return }
                if let issue = error as? SelectionIssue {
                    switch issue {
                    case .blocked, .protected:
                        translator.clear()
                        translator.report(issue)
                        quickWindow.show(near: nil)
                        return
                    default: break
                    }
                }
                translator.show(text, origin: .typed)
                quickWindow.show(near: NSRect(origin: NSEvent.mouseLocation, size: .zero))
            }
        }
    }

    @objc private func clipboardImage() {
        selectionTask?.cancel()
        state.quickTranslator.pasteImage()
        quickWindow.show(near: nil)
    }

    private func showImage(_ image: TranslationImage) {
        selectionTask?.cancel()
        state.quickTranslator.showImage(image)
        quickWindow.show(near: nil)
    }

    /// Let the field's usual Paste handle text. Image paste also works with a text field focused.
    private func pasteImageIfNeeded(_ event: NSEvent) -> Bool {
        guard !ScreenShortcuts.isRecording, !event.isARepeat,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "v",
              NSApp.keyWindow?.attachedSheet == nil else { return false }
        let inPanel = quickWindow.isKeyWindow
        let inMain = window?.isKeyWindow == true && (state.page == .translate || state.page == .documents)
        guard inPanel || inMain, let image = try? TranslationImage.pasted() else { return false }
        if !inPanel, state.page == .documents {
            state.documentTranslation.open(image, target: TranslationDirection.primary(), state: state)
        } else {
            selectionTask?.cancel()
            state.quickTranslator.showImage(image)
        }
        return true
    }

    @objc private func quickSelection() { translateSelection() }

    /// An explicit click on the mouse selection button must never translate unrelated clipboard data.
    private func translateSelection(expectedPID: pid_t? = nil) {
        TextTranslationService.prewarm(target: TranslationDirection.primary())
        selectionTask?.cancel()
        let translator = state.quickTranslator
        selectionTask = Task {
            let source = state.screenTranslation.selectionSource
            do {
                if let expectedPID, NSWorkspace.shared.frontmostApplication?.processIdentifier != expectedPID { throw SelectionIssue.changed }
                let item = try await SelectionAccess.grab(source, excluded: state.blocked)
                try Task.checkCancellation()
                try SelectionPolicy.checkSource(bundle: item.bundle, pid: item.pid, excluded: state.blocked)
                translator.show(item.text, origin: .selection(item.appName), app: item.bundle, destination: item.destination)
                quickWindow.show(near: item.selected?.bounds ?? NSRect(origin: NSEvent.mouseLocation, size: .zero))
            } catch {
                guard !Task.isCancelled else { return }
                translator.clear()
                do {
                    guard expectedPID == nil, let issue = error as? SelectionIssue,
                          issue == .empty || issue == .permission else { throw error }
                    let app = try? source.permittedApplication(excluded: state.blocked)
                    if let image = try TranslationImage.pasted() {
                        translator.showImage(image, app: app?.bundle)
                    } else {
                        guard let text = try PasteboardExchange.text(), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw issue }
                        let focus = issue == .permission ? nil : try? await source.inspectFocus(excluded: state.blocked)
                        try Task.checkCancellation()
                        translator.show(text, origin: .clipboard, app: app?.bundle, destination: InputDestination.focused(focus))
                    }
                    if issue == .permission { translator.note(accessibility: true) }
                } catch {
                    guard !Task.isCancelled else { return }
                    translator.report(error)
                }
                quickWindow.show(near: nil)
            }
        }
    }
    private func quickTranslate(region: Bool) {
        let target = UserDefaults.standard.string(forKey: "screenTargetLanguage") ?? PatterLanguages.localTarget
        state.screenTranslation.capture(area: region, continuous: false, displayID: nil, target: target, state: state,
                                        onProblem: { [weak self] in self?.showScreen() })
    }
    private func applyScreenShortcuts() {
        screenShortcuts.configure(enabled: ScreenShortcuts.enabled)
        ShortcutConflicts.shared.update()
    }
    @objc func showSettings() {
        state.page = AppState.Page.lastSettings
        showControls()
    }

    @objc private func checkForUpdates() {
        state.page = .general
        showControls()
        state.updater.check(manual: true)
    }

    @objc private func showSources() {
        state.page = .sources
        showControls()
    }

    private func showControls() {
        if window == nil {
            let control = ControlWindow.make(size: NSSize(width: 880, height: 625), state: state)
            control.delegate = self
            control.collectionBehavior.insert(.moveToActiveSpace)
            control.center()
            control.setFrameAutosaveName("PatterControl")
            window = control
        }
        if state.page == .sources { state.refresh() }
        if state.page == .models { state.library.refresh() }
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControls()
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let files = urls.filter(\.isFileURL)
        let documents = files.filter { $0.pathExtension.lowercased() == "pdf" || TranslationImage.accepts($0) }
        let audio = files.filter { !documents.contains($0) }
        if !audio.isEmpty { showSources(); state.addFiles(audio) }
        if !documents.isEmpty {
            state.page = .documents
            state.documentTranslation.open(documents.map(TranslationImage.file), target: TranslationDirection.primary(), state: state)
            showControls()
        }
    }

    private func updateStatusGlyph(screenActive: Bool? = nil, documentActive: Bool? = nil) {
        let screen = screenActive ?? state.screenTranslation.busy
        let document = documentActive ?? state.documentTranslation.busy
        let active = state.running || screen || document || browserActive
        if let button = statusItem?.button {
            button.image = StatusGlyph.image(active: active)
            var activities: [String] = []
            if state.monitoringSystem && state.active.isEmpty {
                activities.append(l("Waiting for audio", "正在等待音频"))
            } else if state.running { activities.append(l("Captions", "实时字幕")) }
            else if state.automaticCaptions { activities.append(l("Automatic captions on", "自动字幕已开启")) }
            if screen { activities.append(l("Screen translation", "屏幕翻译")) }
            if document { activities.append(l("Documents", "文档翻译")) }
            if browserActive { activities.append(l("Chrome", "Chrome")) }
            button.toolTip = (["Patter"] + activities).joined(separator: " · ")
        }
    }
    private func activity(_ active: Bool) {
        updateStatusGlyph()
        guard active else {
            silenceTimer?.invalidate()
            transcriptOnly = false
            overlay?.orderOut(nil)
            return
        }
        if overlay == nil {
            let frame = (window?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1000, height: 700)
            let width = min(620, frame.width - 32)
            let panel = SubtitlePanel.make(frame: NSRect(x: frame.midX - width/2, y: frame.minY + 58,
                                                         width: width, height: 104), state: state)
            panel.setFrameAutosaveName("PatterCaptions")
            panel.delegate = self
            if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
                panel.setFrameOrigin(NSPoint(x: frame.midX - width/2, y: frame.minY + 58))
            }
            overlay = panel
        }
        applyCaptionInteraction()
        captionChanged()
    }

    func windowDidMove(_ notification: Notification) {
        (notification.object as? SubtitlePanel)?.saveFrame(usingName: "PatterCaptions")
    }

    private func refreshVisibleCatalog(_ page: AppState.Page?) {
        catalogTimer?.invalidate()
        catalogTimer = nil
        guard page == .sources, window?.isKeyWindow == true else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.state.monitoringSystem else { return }
                self.state.refresh()
            }
        }
        timer.tolerance = 0.4
        catalogTimer = timer
    }
    func windowDidBecomeKey(_ notification: Notification) {
        if notification.object as? NSWindow === window { refreshVisibleCatalog(state.page) }
    }
    func windowDidResignKey(_ notification: Notification) {
        if notification.object as? NSWindow === window { refreshVisibleCatalog(nil) }
    }
    func windowWillClose(_ notification: Notification) {
        if notification.object as? NSWindow === window { state.quickTranslator.cancelVoice(from: .page) }
    }
    func windowWillMiniaturize(_ notification: Notification) {
        if notification.object as? NSWindow === window { state.quickTranslator.cancelVoice(from: .page) }
    }
    func applicationDidHide(_ notification: Notification) { state.quickTranslator.cancelVoice() }

    func applicationWillTerminate(_ notification: Notification) {
        if let pasteMonitor { NSEvent.removeMonitor(pasteMonitor) }
        selectionButton.configure(enabled: false)
        translationFocus.stop()
        selectionTask?.cancel()
        state.quickTranslator.cancelVoice()
        state.updater.shutdown()
        state.inferenceHost.stop()
        BrowserIntegration.stopSessions()
        catalogTimer?.invalidate()
        screenShortcuts.invalidate()
        state.screenTranslation.stop()
        state.documentTranslation.close()
        rewriter.stop()
        UsageLedger.shared.drain()
        state.pipeline.shutdown()
        LocalInferencePool.shared.shutdown()
        state.archive.drain()
    }
}
