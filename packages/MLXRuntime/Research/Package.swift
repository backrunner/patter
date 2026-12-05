// swift-tools-version: 6.3
import PackageDescription

// Reuse the checkout pinned by the production worker. Build that worker once before the research probe.
let package = Package(
    name: "PatterSeparationResearch",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "../.build/checkouts/mlx-swift")],
    targets: [
        .executableTarget(name: "SeparationProbe",
                          dependencies: [.product(name: "MLX", package: "mlx-swift")],
                          path: "SeparationProbe")
    ]
)
