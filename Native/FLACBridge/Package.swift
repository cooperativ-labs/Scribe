// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FLACBridge",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "FLACBridge", targets: ["FLACBridge"]),
    ],
    dependencies: [.package(path: "../../Scribe/Platform")],
    targets: [
        .target(name: "FLACBridge", dependencies: [.product(name: "ScribeFileHash", package: "Platform")]),
        .testTarget(name: "FLACBridgeTests", dependencies: ["FLACBridge"]),
    ]
)
