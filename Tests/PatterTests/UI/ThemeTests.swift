import XCTest
@testable import Patter

final class ThemeTests: XCTestCase {
    /// The accent is written once for SwiftUI, once for AppKit's asset catalog and twice for Chrome.
    func testTheAppAndTheExtensionUseTheSameAccent() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let css = String(format: "light-dark(#%06x,#%06x)", PatterTheme.accentLight, PatterTheme.accentDark)
        for file in ["theme.css", "selection.js"] {
            let text = try String(contentsOf: root.appending(path: "extensions/chrome/\(file)"), encoding: .utf8)
            XCTAssertTrue(text.contains(css), "\(file) uses another accent")
        }
        struct Catalog: Decodable {
            struct Entry: Decodable { struct Value: Decodable { let components: [String: String] }; let color: Value }
            let colors: [Entry]
        }
        let data = try Data(contentsOf: root.appending(path: "apps/macos/Resources/Assets.xcassets/AccentColor.colorset/Contents.json"))
        let colors = try JSONDecoder().decode(Catalog.self, from: data).colors.map { entry in
            ["red", "green", "blue"].reduce(0) { $0 << 8 | (Int(entry.color.components[$1]?.dropFirst(2) ?? "", radix: 16) ?? -1) }
        }
        XCTAssertEqual(colors, [PatterTheme.accentLight, PatterTheme.accentDark])
    }
}
