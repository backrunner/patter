import AppKit

/// Opt-in shortcut near a mouse selection for apps that don't show Services.
@MainActor
final class SelectionButton: NSObject {
    static let enabledKey = "showSelectionTranslationButton"
    private let excluded: () -> Set<String>
    private let translate: (pid_t) -> Void
    private var monitor: Any?
    private var task: Task<Void, Error>?
    private var start: NSPoint?
    private var pid: pid_t?
    private lazy var panel: NSPanel = {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 78, height: 32),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        let button = NSButton(title: l("Translate", "翻译"), target: self, action: #selector(clicked))
        button.bezelStyle = .rounded
        button.controlSize = .large
        button.sizeToFit()
        panel.setContentSize(button.frame.size)
        panel.contentView = button
        return panel
    }()

    init(excluded: @escaping () -> Set<String>, translate: @escaping (pid_t) -> Void) {
        self.excluded = excluded
        self.translate = translate
    }

    func configure(enabled: Bool) {
        guard enabled != (monitor != nil) else { return }
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
            dismiss()
        } else {
            monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .scrollWheel]) { [weak self] event in
                MainActor.assumeIsolated { self?.handle(event) }
            }
        }
    }

    private func handle(_ event: NSEvent) {
        let end = NSEvent.mouseLocation
        if event.type != .leftMouseUp {
            dismiss()
            start = event.type == .leftMouseDown ? end : nil
            return
        }
        defer { start = nil }
        guard let start, event.clickCount > 1 || event.modifierFlags.contains(.shift) || hypot(end.x - start.x, end.y - start.y) > 4,
              let app = NSWorkspace.shared.frontmostApplication, app.activationPolicy == .regular,
              let bundle = app.bundleIdentifier, app.processIdentifier != getpid() else { return }
        let source = app.processIdentifier
        guard (try? SelectionPolicy.checkSource(bundle: bundle, pid: source, excluded: excluded())) != nil else { return }
        task = Task { [weak self] in
            try await Task.sleep(for: .milliseconds(100))
            let selected = try await Task.detached(priority: .utility) { try SelectedTextReader.hasSelection(pid: source) }.value
            guard let self, !Task.isCancelled, selected, app.isActive, !app.isTerminated,
                  let area = NSScreen.screens.first(where: { $0.frame.contains(end) })?.visibleFrame else { return }
            self.pid = source
            let size = self.panel.frame.size
            let y = end.y - size.height - 10
            self.panel.setFrameOrigin(NSPoint(x: min(max(end.x - size.width / 2, area.minX), area.maxX - size.width),
                                              y: y < area.minY ? end.y + 10 : y))
            self.panel.orderFrontRegardless()
            try await Task.sleep(for: .seconds(5))
            self.dismiss()
        }
    }

    @objc private func clicked() {
        let source = pid
        dismiss()
        if let source, NSWorkspace.shared.frontmostApplication?.processIdentifier == source { translate(source) }
    }

    private func dismiss() {
        task?.cancel()
        task = nil
        if pid != nil { panel.orderOut(nil) }
        pid = nil
    }
}
