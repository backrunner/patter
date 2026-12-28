import AppKit
import SwiftUI
import XCTest
@testable import Patter

@MainActor
final class SystemPrivacyTests: XCTestCase {
    func testOpeningPrivacyAndReturningFromSettingsOnlyRefreshStatus() {
        var granted = false
        var screenChecks: [Bool] = []
        var selectionChecks: [Bool] = []
        func access(_ read: @escaping () -> Bool) -> SystemPrivacy {
            SystemPrivacy(isAllowed: read, request: { XCTFail("Unexpected prompt"); return false },
                          openSettings: { XCTFail("Unexpected settings navigation") })
        }
        let section = SystemPermissionsSection(
            screenRecording: access { screenChecks.append(granted); return granted },
            accessibility: access { selectionChecks.append(granted); return granted }
        )
        let host = NSHostingView(rootView: Form { section }.formStyle(.grouped))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.layoutIfNeeded()
        XCTAssertEqual(screenChecks.last, false)
        XCTAssertEqual(selectionChecks.last, false)

        granted = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertEqual(screenChecks.last, true)
        XCTAssertEqual(selectionChecks.last, true)
    }

    func testManageRequestsBeforeOpeningSettingsAndSkipsAnUnnecessaryPrompt() {
        var events: [String] = []
        var granted = false
        let permission = SystemPrivacy(
            isAllowed: { granted },
            request: { events.append("request"); return false },
            openSettings: { events.append("settings") }
        )
        XCTAssertFalse(permission.isAllowed())
        XCTAssertTrue(events.isEmpty)
        permission.manage()
        XCTAssertEqual(events, ["request", "settings"])

        granted = true
        events.removeAll()
        permission.manage()
        XCTAssertEqual(events, ["settings"])
        XCTAssertTrue(permission.requestIfNeeded())
        XCTAssertEqual(events, ["settings"])
    }

    func testGrantDuringRequestDoesNotOpenSettings() {
        var requested = 0
        let permission = SystemPrivacy(
            isAllowed: { false },
            request: { requested += 1; return true },
            openSettings: { XCTFail("The request succeeded") }
        )
        permission.manage()
        XCTAssertEqual(requested, 1)
        XCTAssertTrue(permission.requestIfNeeded())
        XCTAssertEqual(requested, 2)
    }

    func testWrappedSettingsLabelCentersItsControl() throws {
        final class Frames {
            var label: CGRect?
            var control: CGRect?
        }
        let frames = Frames()
        let row = LabeledContent {
            HStack(spacing: 8) {
                StatusBadge(text: "Not allowed")
                Button("Allow…") {}
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.control = $0 }
        } label: {
            SettingsLabel(title: "Screen recording", detail: "Translate text on screen. This description wraps to several lines.")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames.label = $0 }
        }
        .labeledContentStyle(CenteredSettingsRowStyle())
        let host = NSHostingView(rootView: row.frame(width: 330))
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        let label = try XCTUnwrap(frames.label)
        let control = try XCTUnwrap(frames.control)
        XCTAssertGreaterThan(label.height, control.height)
        XCTAssertEqual(label.midY, control.midY, accuracy: 1)
    }
}
