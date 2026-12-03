// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TinycastNative",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "TinycastNative", targets: ["TinycastNative"]),
        .executable(name: "TinycastChecks", targets: ["TinycastChecks"]),
        .library(name: "TinycastKit", targets: ["TinycastKit"]),
    ],
    targets: [
        .target(name: "TinycastKit"),
        .executableTarget(name: "TinycastNative", dependencies: ["TinycastKit"]),
        .executableTarget(name: "TinycastChecks", dependencies: ["TinycastKit"]),
    ]
)
