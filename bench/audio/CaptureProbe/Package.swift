// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CaptureProbe",
    platforms: [.macOS("14.2")],
    dependencies: [.package(path: "../../../packages/CaptureKit")],
    targets: [.executableTarget(
        name: "PatterCaptureProbe",
        dependencies: [.product(name: "CaptureKit", package: "CaptureKit")]
    )]
)
