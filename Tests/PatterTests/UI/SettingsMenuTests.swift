import AppKit
import SwiftUI
import XCTest
@testable import Patter

final class SettingsMenuTests: XCTestCase {
    @MainActor func testStatusButtonShowsQuickPanelWhoseSettingsEntryReusesTheWindow() async throws {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        delegate.configureStatusItem()
        let status = try XCTUnwrap(delegate.statusItem)
        defer { NSStatusBar.system.removeStatusItem(status) }
        let button = try XCTUnwrap(status.button)
        let action = try XCTUnwrap(button.action)
        let target = try XCTUnwrap(button.target)
        func controlWindows() -> [NSWindow] {
            app.windows.filter { $0.contentView is NSHostingView<ControlView> && $0.isVisible }
        }

        // A click opens the quick panel, not the settings window. A test host without a
        // menu bar gives the status item a zero-height window that a popover can't attach to.
        XCTAssertTrue(button.sendAction(action, to: target))
        if let frame = button.window?.frame, frame.height > 0 { XCTAssertTrue(delegate.isQuickPanelShown) }
        XCTAssertTrue(controlWindows().isEmpty)

        delegate.perform(.openSettings)
        let window = try XCTUnwrap(controlWindows().first)
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView as? NSHostingView<ControlView>)
        let state = view.rootView.state
        XCTAssertEqual(state.page?.isSettings, true)
        XCTAssertTrue(window.isVisible)

        state.page = .transcript
        delegate.perform(.openSettings)
        XCTAssertEqual(state.page?.isSettings, true)
        XCTAssertEqual(controlWindows(), [window])

        window.close()
        XCTAssertFalse(window.isVisible)
        delegate.perform(.openSettings)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(controlWindows(), [window])

        func waitForMiniaturization(_ value: Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while window.isMiniaturized != value && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(window.isMiniaturized, value)
        }
        window.miniaturize(nil)
        try await waitForMiniaturization(true)
        delegate.perform(.openSettings)
        try await waitForMiniaturization(false)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(controlWindows(), [window])
    }

    @MainActor func testStatusGlyphIsATemplateInBothStates() {
        for active in [false, true] {
            let image = StatusGlyph.image(active: active)
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, StatusGlyph.size)
        }
    }
}
