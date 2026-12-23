import AppKit
import SwiftUI
import XCTest
@testable import Patter

@MainActor
final class CaptionLayoutTests: XCTestCase {
    private let source = "Google Chrome Helper (Renderer) · Left"

    private func withCaptions(lines: Int = 3, size: Double = 20, labels: Bool = true, _ check: (AppState) throws -> Void) throws {
        _ = NSApplication.shared
        let defaults = UserDefaults.standard
        let old = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        defer { defaults.setVolatileDomain(old, forName: UserDefaults.argumentDomain) }
        defaults.setVolatileDomain(["captionLines": lines, "captionSize": size, "captionMaxSources": 4,
                                    "captionLayout": "bilingual", "captionPrevious": true, "captionSourceLabels": labels,
                                    "captionCentered": false, "captionOpacity": 1.0, "subtitleLight": false,
                                    "subtitleShadow": false, "subtitleTypeface": "system"], forName: UserDefaults.argumentDomain)
        let state = AppState(saveTranscripts: { false })
        defer { state.pipeline.shutdown() }
        state.active = [1: source]
        try check(state)
    }

    private func line(_ text: String, translation: String? = nil, id: UInt64 = 1) -> Caption {
        Caption(id: .init(source: id, epoch: 1, segment: 1), sourceID: id, source: id == 1 ? source : "Travel",
                start: 0, end: 1, text: text, translation: translation, languages: ["English"],
                translationPending: translation == nil)
    }

    private func render(_ state: AppState, width: CGFloat = 620, height: CGFloat = 104) throws -> CGImage {
        let view = CaptionView(state: state).frame(width: width, height: height)
        return try XCTUnwrap(ImageRenderer(content: view).cgImage)
    }

    // Compare unchanged pixels within the same run, independent of the OS's font rasterizer.
    private func ink(_ image: CGImage, in rect: CGRect) throws -> [UInt8] {
        let crop = try XCTUnwrap(image.cropping(to: rect))
        let context = try XCTUnwrap(CGContext(data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8,
                                              bytesPerRow: crop.width, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(crop, in: CGRect(origin: .zero, size: rect.size))
        let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let pixels = Array(UnsafeBufferPointer(start: bytes, count: crop.width * crop.height))
        XCTAssertTrue(pixels.contains { $0 > 100 }, "Expected visible text in \(rect)")
        return pixels
    }

    private func assertVerticallyCentered(_ image: CGImage, file: StaticString = #filePath, line: UInt = #line) throws {
        let pixels = try ink(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let first = try XCTUnwrap(pixels.firstIndex { $0 > 100 }) / image.width
        let last = try XCTUnwrap(pixels.lastIndex { $0 > 100 }) / image.width
        // Allow for font ascenders and descenders outside the painted glyphs.
        XCTAssertEqual(first, image.height - last - 1, accuracy: 4, "Uneven top and bottom margins", file: file, line: line)
    }

    func testVisibleBlockRecentersOnlyWhenLineCountChanges() throws {
        try withCaptions { state in
            let text = "The library opens"
            state.latest[1] = line(text)
            let draft = try render(state)
            state.latest[1] = line(text + " on Friday.")
            let extended = try render(state)
            // The first part of both the source name and the original must stay put.
            let prefix = CGRect(x: 12, y: 30, width: 110, height: 44)
            XCTAssertTrue(try ink(draft, in: prefix) == ink(extended, in: prefix))
            state.latest[1] = line(text + String(repeating: " More words.", count: 10))
            let wrapped = try render(state)
            state.latest[1] = line(text, translation: "图书馆周五开放。")
            let translated = try render(state)
            for image in [draft, extended, wrapped, translated] { try assertVerticallyCentered(image) }
            _ = try ink(translated, in: CGRect(x: 205, y: 18, width: 38, height: 15))
            _ = try ink(translated, in: CGRect(x: 12, y: 62, width: 150, height: 21))
            XCTAssertTrue(CaptionMetrics(panelHeight: 65, panelWidth: 260, sources: [source], style: CaptionStyle()).showsHeader)
            let narrow = try render(state, width: 260, height: 65)
            _ = try ink(narrow, in: CGRect(x: 190, y: 0, width: 55, height: 17))
            _ = try ink(narrow, in: CGRect(x: 12, y: 40, width: 125, height: 22))
        }
    }

    func testOneThroughFourActualLinesCenterIndependentlyOfLineLimit() throws {
        try withCaptions(lines: 4, labels: false) { state in
            for count in 1...4 {
                var caption = line(Array(repeating: "字幕", count: count).joined(separator: "\n"))
                caption.translationPending = false
                state.latest[1] = caption
                let frame = try render(state, height: 180)
                try assertVerticallyCentered(frame)
                // Both ends of the block must render, even when all four lines are used.
                let y = 90 - count * 12
                for index in 0..<count {
                    _ = try ink(frame, in: CGRect(x: 16, y: y + index * 24 + 4, width: 58, height: 15))
                }
            }
        }
    }

    func testCompactSourceNamesLeaveSpaceForTextAndScrollOnlyWhenNeeded() throws {
        try withCaptions { _ in
            let style = CaptionStyle()
            let short = CaptionMetrics(panelHeight: 104, sources: ["Safari", "Music", "TV", "Podcasts"], style: style)
            let long = CaptionMetrics(panelHeight: 104, sources: [source, "Music", "TV", "Podcasts"], style: style)
            XCTAssertFalse(short.showsHeader)
            XCTAssertFalse(long.needsScrolling)
            XCTAssertGreaterThan(long.columnWidth, short.columnWidth)
            XCTAssertLessThanOrEqual(4 * long.height + 3 * long.gap + 2 * CaptionMetrics.inset, 104)
            XCTAssertTrue(CaptionMetrics(panelHeight: 65, sources: [source, "Music", "TV", "Podcasts"], style: style).needsScrolling)
        }
    }

    func testLargeCustomTypeFitsAtLeastOneLineInASavedSmallWindow() throws {
        try withCaptions(size: CaptionStyle.sizeRange.upperBound) { state in
            state.latest[1] = line("Library", translation: "书")
            let panel = SubtitlePanel.make(frame: NSRect(x: 100, y: 100, width: 260, height: 65), state: state)
            panel.isReleasedWhenClosed = false
            defer { panel.close() }
            XCTAssertGreaterThan(panel.contentMinSize.height, 65)
            XCTAssertGreaterThanOrEqual(panel.frame.height, panel.contentMinSize.height)
            let frame = try render(state, width: panel.frame.width, height: panel.frame.height)
            _ = try ink(frame, in: CGRect(x: 124, y: 12, width: 110, height: 60))
        }
    }

    func testBilingualDraftStaysVisibleDuringLanguageDetectionWithAnIdlePeer() throws {
        try withCaptions(lines: 4, size: 23) { state in
            state.active[2] = "Travel"
            state.latest[1] = line("The library.", translation: "图书馆。")
            let before = try render(state, width: 740, height: 142)
            var draft = line("The library opens")
            draft.languages = []
            draft.retainedTranslation = "图书馆。"
            state.latest[1] = draft
            let after = try render(state, width: 740, height: 142)
            for rect in [CGRect(x: 190, y: 10, width: 72, height: 22), CGRect(x: 190, y: 37, width: 90, height: 25)] {
                XCTAssertTrue(try ink(before, in: rect) == ink(after, in: rect))
            }
        }
    }

    func testDefaultWindowFitsTwoBilingualColumnsAndKeepsTheSecondStill() throws {
        try withCaptions { state in
            let other = "Microsoft Teams (work or school) · Right"
            state.active[2] = other
            let names = [source, other]
            let style = CaptionStyle()
            let wide = CaptionMetrics(panelHeight: 104, panelWidth: 620, sources: names, style: style)
            XCTAssertTrue(wide.sideBySide)
            XCTAssertTrue(wide.showsHeader)
            XCTAssertGreaterThanOrEqual(wide.lines, 2)
            XCTAssertFalse(CaptionMetrics(panelHeight: 104, panelWidth: 460, sources: names, style: style).sideBySide)
            state.latest[2] = line("The train leaves at noon.", translation: "火车中午出发。", id: 2)
            let right = CGRect(x: 311, y: 0, width: 309, height: 104)
            let idle = try ink(render(state), in: right)
            state.latest[1] = line(String(repeating: "The library opens on Friday. ", count: 4))
            XCTAssertTrue(try ink(render(state), in: right) == idle)
            state.latest[1] = line("The library opens on Friday.", translation: "图书馆周五开放。")
            let translated = try render(state)
            XCTAssertTrue(try ink(translated, in: right) == idle)
            for x in [CGFloat(0), 310] {
                // End of the long name, original and translation in each half.
                _ = try ink(translated, in: CGRect(x: x + 215, y: 19, width: 28, height: 15))
                _ = try ink(translated, in: CGRect(x: x + 20, y: 38, width: 80, height: 18))
                _ = try ink(translated, in: CGRect(x: x + 20, y: 61, width: 80, height: 22))
            }
        }
    }

    func testOtherSourceDoesNotMoveWhenFirstSourceUpdates() throws {
        try withCaptions(lines: 4, size: 23) { state in
            state.active[2] = "Travel"
            state.latest[2] = line("The train leaves at noon.", translation: "火车中午出发。", id: 2)
            let second = CGRect(x: 0, y: 71, width: 740, height: 71)
            let idle = try ink(render(state, width: 740, height: 142), in: second)
            state.latest[1] = line("The library")
            state.latest[1]?.languages = []
            let partial = try ink(render(state, width: 740, height: 142), in: second)
            state.latest[1] = line("The library opens on Friday.")
            let before = try ink(render(state, width: 740, height: 142), in: second)
            state.latest[1] = line("The library opens on Friday.", translation: "图书馆周五开放。")
            let after = try ink(render(state, width: 740, height: 142), in: second)
            XCTAssertTrue(idle == before)
            XCTAssertTrue(partial == before)
            XCTAssertTrue(before == after)
            for labels in [["en-US"], ["English", "en"], []] {
                state.latest[1]?.languages = labels
                XCTAssertTrue(try ink(render(state, width: 740, height: 142), in: second) == before)
            }
        }
    }
}
