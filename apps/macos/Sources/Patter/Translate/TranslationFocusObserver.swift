import AppKit
import ApplicationServices

/// Observe only the source app while a translation is on screen. Apps that don't
/// publish AX notifications are checked again on activation and before writing.
@MainActor
final class TranslationFocusObserver {
    private var observer: AXObserver?
    private var pid: pid_t?
    private var reading: Task<Void, Never>?
    private var refresh: (() -> Void)?

    deinit {
        reading?.cancel()
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    func stop() {
        reading?.cancel()
        reading = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        pid = nil
        refresh = nil
    }

    func update(source: SelectionSource, model: QuickTranslator, excluded: Set<String>, isKey: Bool) {
        guard AXIsProcessTrusted(), let app = try? source.permittedApplication(excluded: excluded) else {
            stop()
            model.updateFocus(nil)
            return
        }
        if pid != app.pid {
            stop()
            if model.destination?.pid != app.pid { model.updateFocus(nil) }
            observe(app.pid)
        }
        refresh = { [weak self] in
            self?.reading?.cancel()
            self?.reading = Task {
                // Focus and selection changes often arrive in one burst.
                try? await Task.sleep(for: .milliseconds(75))
                guard !Task.isCancelled else { return }
                let focus = try? await source.inspectFocus(excluded: excluded, readSelection: isKey)
                guard !Task.isCancelled, !model.output.isEmpty else { return }
                model.updateFocus(focus?.pid == app.pid ? focus : nil)
            }
        }
        refresh?()
    }

    private func observe(_ pid: pid_t) {
        self.pid = pid
        var created: AXObserver?
        let result = AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<TranslationFocusObserver>.fromOpaque(context).takeUnretainedValue().refresh?()
            }
        }, &created)
        guard result == .success, let created else { return }
        observer = created
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let context = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification, kAXSelectedTextChangedNotification] {
            AXObserverAddNotification(created, app, name as CFString, context)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .commonModes)
    }
}
