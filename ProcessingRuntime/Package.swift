// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ProcessingRuntime",
    platforms: [.macOS(.v14)],
    products: [.library(name: "ProcessingRuntime", type: .dynamic, targets: ["ProcessingRuntime"])],
    dependencies: [
        .package(name: "CallRecorder", path: ".."),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.1"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: ["Diarizer"]),
    ],
    targets: [
        .target(name: "ProcessingRuntime", dependencies: [
            .product(name: "ProcessKit", package: "CallRecorder"),
            .product(name: "WhisperKit", package: "argmax-oss-swift"),
            .product(name: "FluidAudio", package: "FluidAudio"),
        ]),
        .testTarget(name: "ProcessingRuntimeTests", dependencies: ["ProcessingRuntime"]),
    ],
    swiftLanguageModes: [.v5]
)
