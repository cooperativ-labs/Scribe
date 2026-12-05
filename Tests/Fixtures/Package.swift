// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ScribeAudioFixtures",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "generate-audio-fixtures", targets: ["FixtureGenerator"]),
    ],
    dependencies: [.package(path: "../../Tools/AudioMetrics")],
    targets: [
        .executableTarget(name: "FixtureGenerator", dependencies: [
            .product(name: "AudioMetricsCore", package: "AudioMetrics"),
        ]),
    ]
)
