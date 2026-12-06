// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "PatterMLXRuntime",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "patter-mlx-worker", targets: ["PatterWorker"])],
    dependencies: [
        .package(path: "../LanguageKit"),
        .package(url: "https://github.com/Neywa-Labs/mlx-audio-swift", revision: "c7755e2504181a771941bb6f9f26ea79b3cdfce3"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", revision: "dec056a552caea01ce8992b4c82ca25892d442f7"),
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.0")),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.4.0"),
    ],
    targets: [
        .executableTarget(
            name: "PatterWorker",
            dependencies: [
                .product(name: "PatterLanguageKit", package: "LanguageKit"),
                .product(name: "MLXAudioVAD", package: "mlx-audio-swift"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]),
        .testTarget(name: "PatterWorkerTests", dependencies: ["PatterWorker"]),
    ])
