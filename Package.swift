// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "StageView",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "StageView", path: "Sources/StageView"),
        .testTarget(name: "StageViewTests", dependencies: ["StageView"], path: "Tests/StageViewTests"),
    ]
)
