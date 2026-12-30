// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Parrot",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/Blaizzy/mlx-audio-swift.git", revision: "6f0d9ad"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm.git", from: "2.31.0"),
        .package(url: "https://github.com/huggingface/swift-huggingface.git", from: "0.9.0"),
    ],
    targets: [
        .target(
            name: "ParrotCore",
            path: "Sources/ParrotCore"
        ),
        .executableTarget(
            name: "Parrot",
            dependencies: [
                "ParrotCore",
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
            ],
            path: "Sources/Parrot",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .testTarget(
            name: "ParrotCoreTests",
            dependencies: ["ParrotCore"],
            path: "Tests/ParrotCoreTests"
        ),
        .testTarget(name: "ParrotTests", dependencies: ["Parrot", "ParrotCore"]),
    ],
    swiftLanguageModes: [.v5]
)
