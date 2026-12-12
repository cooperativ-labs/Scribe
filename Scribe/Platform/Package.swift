// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Platform",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "Platform", targets: ["Platform"]),
        .library(name: "ScribeFileHash", targets: ["ScribeFileHash"]),
        .library(name: "PlatformTestSupport", targets: ["PlatformTestSupport"]),
    ],
    dependencies: [.package(path: "../App")],
    targets: [
        .target(name: "ScribeFileHash"),
        .target(name: "Platform", dependencies: [
            "ScribeFileHash",
            .product(name: "ScribeAppCore", package: "app")
        ]),
        .target(name: "PlatformTestSupport", dependencies: ["Platform"], path: "Tests/Support"),
        .testTarget(name: "PlatformTests", dependencies: ["Platform", "PlatformTestSupport"])
    ]
)
