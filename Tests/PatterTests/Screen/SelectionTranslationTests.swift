import AppKit
import ApplicationServices
import XCTest
@testable import Patter

final class SelectionTranslationTests: XCTestCase {
    @MainActor func testControlledAppKitSelectionAndSecureControl() throws {
        let window = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 400,height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        let ordinary = NSTextView(frame: NSRect(x: 0,y: 40,width: 400,height: 70))
        let secure = NSSecureTextField(frame: NSRect(x: 0,y: 0,width: 400,height: 25))
        window.contentView?.addSubview(ordinary); window.contentView?.addSubview(secure)
        ordinary.string = "Leave this outside. Read only the library phrase. Leave the rest outside."
        ordinary.setSelectedRange((ordinary.string as NSString).range(of: "the library phrase"))
        let selected = try SelectionPolicy.read(focused: 0, traits: { index in
            .init(role: index == 0 ? ordinary.accessibilityRole()?.rawValue ?? "" : kAXWindowRole,
                  subrole: nil, protected: false)
        }, parent: { _ in 1 }, selectionLength: { ordinary.selectedRange().length }, verifyFocus: {},
        selected: { ordinary.accessibilitySelectedText() })
        XCTAssertEqual(selected, "the library phrase")

        secure.stringValue = "fixture password"
        let subrole = try XCTUnwrap(secure.cell?.accessibilitySubrole()?.rawValue)
        XCTAssertEqual(subrole, kAXSecureTextFieldSubrole)
        XCTAssertThrowsError(try SelectionPolicy.read(focused: 0, traits: { _ in
            .init(role: kAXTextFieldRole, subrole: subrole, protected: false)
        }, parent: { _ in nil }, selectionLength: { XCTFail("Read protected range"); return 1 }, verifyFocus: {},
        selected: { XCTFail("Read protected text"); return nil }))
    }

    func testProtectedAncestorEmptyLimitLostFocusAndMissingBoundaryFailBeforeContentRead() {
        func run(_ mode: String) throws -> String {
            try SelectionPolicy.read(focused: 0, traits: { i in
                .init(role: i == 1 ? kAXWindowRole : kAXTextAreaRole, subrole: nil, protected: i == 1 && mode == "ancestor")
            }, parent: { _ in mode == "noBoundary" ? nil : 1 },
            selectionLength: { mode == "empty" ? 0 : mode == "tooLong" ? 50_000 : 3 },
            verifyFocus: { if mode == "changed" { throw SelectionIssue.changed } },
            selected: { XCTFail("Read text for \(mode)"); return nil })
        }
        for scenario in ["ancestor","noBoundary","empty","tooLong","changed"] {
            XCTAssertThrowsError(try run(scenario))
        }
        XCTAssertThrowsError(try SelectionPolicy.checkSource(bundle: "com.example.Private.Helper", pid: 18, excluded: ["com.example.Private"]))
        XCTAssertThrowsError(try SelectionPolicy.checkSource(bundle: "com.example.Other", pid: 18, excluded: ["pid:18@123"]))
        XCTAssertNoThrow(try SelectionPolicy.checkSource(bundle: "com.example.Reader", pid: 19, excluded: ["com.example.Private"]))
    }

    func testChangedFocusAfterReadDiscardsText() {
        var checks = 0
        XCTAssertThrowsError(try SelectionPolicy.read(focused: 0, traits: { _ in
            .init(role: kAXWindowRole, subrole: nil, protected: false)
        }, parent: { _ in nil }, selectionLength: { nil }, verifyFocus: {
            checks += 1; if checks == 2 { throw SelectionIssue.changed }
        }, selected: { "selected fixture" }))
        XCTAssertEqual(checks, 2)
    }

    @MainActor func testAXTransportTargetsOnlyOwnedWindowWhenAlreadyTrusted() async throws {
        guard AXIsProcessTrusted() else {
            XCTAssertThrowsError(try SelectedTextReader.read(pid: getpid())) { error in
                guard case SelectionIssue.permission = error else { XCTFail("Expected accessibility permission status"); return }
            }
            throw XCTSkip("Accessibility permission is absent. The denial path was verified without prompting.")
        }
        guard let path = ProcessInfo.processInfo.environment["PATTER_AX_FIXTURE"] else {
            throw XCTSkip("Run bench/ui/selected-text to launch the isolated AX fixture.")
        }
        let dir = URL(fileURLWithPath: path)
        let pid = try XCTUnwrap(pid_t(try String(contentsOf: dir.appending(path: "pid"), encoding: .utf8)))
        let owned = try XCTUnwrap(NSRunningApplication(processIdentifier: pid))
        let bundle = dir.appending(path: "PatterSelectionFixture.app").resolvingSymlinksInPath()
        XCTAssertEqual(owned.bundleIdentifier, "app.patter.qa.selection")
        guard owned.bundleURL?.resolvingSymlinksInPath().path == bundle.path else { return XCTFail("Unexpected fixture process") }
        func stage(_ value: String) async throws {
            try value.write(to: dir.appending(path: "command"), atomically: true, encoding: .utf8)
            for _ in 0..<60 {
                if (try? String(contentsOf: dir.appending(path: "ready"), encoding: .utf8)) == value && owned.isActive { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw SelectionIssue.changed
        }
        try await stage("ordinary")
        let result = try await Task.detached { try SelectedTextReader.read(pid: pid) }.value
        XCTAssertEqual(result, "The library opens on Friday.")
        try await stage("secure")
        do {
            _ = try await Task.detached { try SelectedTextReader.read(pid: pid) }.value
            XCTFail("Secure AX control was read")
        } catch SelectionIssue.protected {}
        try await stage("empty")
        do {
            _ = try await Task.detached { try SelectedTextReader.read(pid: pid) }.value
            XCTFail("An empty selection returned content")
        } catch SelectionIssue.empty {}

    }
}
