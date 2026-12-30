// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TranscriptionWorker",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ScribeInference", targets: ["ScribeInference"]),
        .library(name: "TranscriptionWorkerSupport", targets: ["TranscriptionWorkerSupport"]),
        .executable(name: "TranscriptionWorker", targets: ["TranscriptionWorker"]),
        .executable(name: "ASRBenchmark", targets: ["ASRBenchmark"]),
        .executable(name: "DiarizationBenchmark", targets: ["DiarizationBenchmark"]),
        .executable(name: "ShortTurnBenchmark", targets: ["ShortTurnBenchmark"]),
        .executable(name: "SpeakerEnrollmentCalibration", targets: ["SpeakerEnrollmentCalibration"]),
    ],
    dependencies: [
        // Keep the release exact: ASR token timing, long-file merge behavior,
        // and offline diarization are part of the worker protocol contract.
        // Use the default package traits for local Community-1/VBx inference.
        // Models remain staged locally; runtime downloads stay disabled.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.3"),
        .package(path: "../../Modules/Speakers"),
        .package(path: "../../Scribe/App"),
        .package(path: "../../Scribe/Platform"),
    ],
    targets: [
        .target(
            name: "ScribeInference",
            dependencies: [
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "ScribeAppCore", package: "app"),
                .product(name: "ScribeFileHash", package: "Platform"),
            ]
        ),
        .target(
            name: "TranscriptionWorkerSupport",
            dependencies: [
                "ScribeInference",
                .product(name: "ScribeAppCore", package: "app"),
                .product(name: "ScribeFileHash", package: "Platform"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            resources: [.copy("Resources/silero-vad-unified-256ms-v6.2.1.mlmodelc")]
        ),
        .executableTarget(name: "TranscriptionWorker", dependencies: ["TranscriptionWorkerSupport"]),
        // Command-line parsing for the developer programs only; the shipped
        // worker does not link it.
        .target(name: "ToolArguments"),
        .executableTarget(name: "ASRBenchmark", dependencies: ["TranscriptionWorkerSupport", "ToolArguments"]),
        .executableTarget(name: "DiarizationBenchmark", dependencies: ["TranscriptionWorkerSupport", "ToolArguments"]),
        .executableTarget(name: "ShortTurnBenchmark", dependencies: ["TranscriptionWorkerSupport"]),
        .executableTarget(
            name: "SpeakerEnrollmentCalibration",
            dependencies: [
                "TranscriptionWorkerSupport",
                "ToolArguments",
                .product(name: "Speakers", package: "Speakers"),
            ]
        ),
        .testTarget(
            name: "TranscriptionWorkerSupportTests",
            dependencies: [
                "TranscriptionWorkerSupport",
                "ScribeInference",
                "TranscriptionWorker",
                .product(name: "ScribeAppCore", package: "app"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ]
        ),
    ]
)
