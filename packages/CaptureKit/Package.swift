// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CaptureKit",
    platforms: [.macOS("14.2")],
    products: [.library(name: "CaptureKit", targets: ["CaptureKit"])],
    targets: [
        .target(name: "CAudioBuffer", linkerSettings: [.linkedFramework("Accelerate")]),
        .target(name: "CaptureKit", dependencies: ["CAudioBuffer"]),
        .testTarget(name: "CaptureKitTests", dependencies: ["CaptureKit", "CAudioBuffer"])
    ]
)
