// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Patter",
    platforms: [.macOS("14.2")],
    dependencies: [.package(path: "packages/CaptureKit"), .package(path: "packages/LanguageKit")],
    targets: [
        .systemLibrary(name: "PatterCore", path: "crates/patter-core/include"),
        .executableTarget(
            name: "Patter",
            dependencies: ["PatterCore", .product(name: "CaptureKit", package: "CaptureKit"),
                           .product(name: "PatterLanguageKit", package: "LanguageKit")],
            path: "apps/macos/Sources/Patter",
            linkerSettings: [.linkedLibrary("patter_core")]
        ),
        .testTarget(name: "PatterTests", dependencies: ["Patter", "PatterCore", .product(name: "PatterLanguageKit", package: "LanguageKit")]),
    ]
)
