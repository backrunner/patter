import AppKit

@MainActor final class Fixture: NSObject, NSApplicationDelegate {
    let directory = URL(fileURLWithPath: CommandLine.arguments[1])
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 370, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
    let text = NSTextView(), secure = NSSecureTextField()
    var stage = ""
    var timer: Timer?
    func applicationDidFinishLaunching(_ note: Notification) {
        window.title = "Patter Selection Fixture"
        window.center(); window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        tick()
        timer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        try? String(getpid()).write(to: directory.appending(path: "pid"), atomically: true, encoding: .utf8)
    }
    func tick() {
        let next = (try? String(contentsOf: directory.appending(path: "command"), encoding: .utf8)) ?? "ordinary"
        guard stage != next else { return }
        stage = next
        if next == "quit" { NSApp.terminate(nil); return }
        if next == "secure" {
            secure.stringValue = "fixture password"; window.contentView = secure
            window.makeFirstResponder(secure); secure.selectText(nil)
        } else {
            text.string = "Outside before. The library opens on Friday. Outside after."; window.contentView = text
            window.makeFirstResponder(text)
            text.setSelectedRange(next == "empty" ? NSRange(location: 0, length: 0) : (text.string as NSString).range(of: "The library opens on Friday."))
        }
        try? next.write(to: directory.appending(path: "ready"), atomically: true, encoding: .utf8)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared, fixture = Fixture()
    app.setActivationPolicy(.regular); app.delegate = fixture
    withExtendedLifetime(fixture) { app.run() }
}
