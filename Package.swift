// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Lyre",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "lyre", targets: ["lyre"]),
        .executable(name: "LyreApp", targets: ["LyreApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.17.4"),
        // Pinned: the package uses unsafe flags, which SwiftPM only accepts from a revision.
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", revision: "b7c7971d94c4f73de910797593851d00858daf19"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", from: "3.31.4"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", from: "0.9.0"),
        .package(url: "https://github.com/huggingface/swift-transformers.git", from: "1.3.0"),
    ],
    targets: [
        .target(name: "LyreCore"),
        .target(name: "LyreASR", dependencies: [
            "LyreCore",
            .product(name: "FluidAudio", package: "FluidAudio"),
            .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
            .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
        ]),
        .target(name: "LyreCleanup", dependencies: [
            "LyreCore",
            .product(name: "MLXLLM", package: "mlx-swift-lm"),
            .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
            .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
            .product(name: "HuggingFace", package: "swift-huggingface"),
            .product(name: "Tokenizers", package: "swift-transformers"),
        ]),
        .executableTarget(name: "lyre", dependencies: ["LyreCore", "LyreASR", "LyreCleanup"]),
        .executableTarget(name: "LyreApp", dependencies: ["LyreCore", "LyreASR", "LyreCleanup"]),
        .testTarget(name: "LyreAppTests", dependencies: ["LyreApp", "LyreCleanup", "LyreCore"]),
        .testTarget(name: "LyreCoreTests", dependencies: ["LyreCore"]),
        .testTarget(name: "LyreCleanupTests", dependencies: ["LyreCleanup", "LyreCore"]),
        .testTarget(name: "LyreASRTests", dependencies: ["LyreASR", "LyreCore"]),
    ],
    swiftLanguageModes: [.v5]
)
