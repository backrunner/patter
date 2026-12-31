// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PatterLanguageKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "PatterLanguageKit", targets: ["PatterLanguageKit"])],
    targets: [.target(name: "PatterLanguageKit")]
)
