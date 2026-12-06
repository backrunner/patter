import AppKit
import XCTest
@testable import Patter

final class SubtitlePanelTests: XCTestCase {
    @MainActor func testDraggingAcrossSubtitleUpdatesAndRestoringPosition() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 160, y: 160, width: 400, height: 100)
        func panel() -> SubtitlePanel {
            let panel = SubtitlePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable],
                                      backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            return panel
        }
        let window = panel()
        let savedName = "Patter-test-" + UUID().uuidString
        defer { window.close(); NSWindow.removeFrame(usingName: savedName) }
        func mouse(_ event: NSEvent.EventType, at screen: NSPoint) throws {
            let input = try XCTUnwrap(NSEvent.mouseEvent(with: event, location: window.convertPoint(fromScreen: screen),
                                                       modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(input)
        }
        try mouse(.leftMouseDown, at: NSPoint(x: 220, y: 200))
        try mouse(.leftMouseDragged, at: NSPoint(x: 240, y: 205))
        window.contentView = NSTextField(labelWithString: "Updated caption")
        try mouse(.leftMouseDragged, at: NSPoint(x: 280, y: 220))
        try mouse(.leftMouseUp, at: NSPoint(x: 280, y: 220))
        XCTAssertEqual(window.frame.origin, NSPoint(x: 220, y: 180))
        window.saveFrame(usingName: savedName)
        let reopened = panel()
        defer { reopened.close() }
        XCTAssertTrue(reopened.setFrameUsingName(savedName))
        XCTAssertEqual(reopened.frame.origin, window.frame.origin)
    }
}
