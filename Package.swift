// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "StageView",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "StageView", dependencies: ["StageViewAgent"], path: "Sources/StageView"),
        // What StageView and its MCP helper share: the tool list, JSON-RPC and how they find each other.
        .target(name: "StageViewAgent", path: "Sources/StageViewAgent"),
        // StageView.app/Contents/MacOS/stageview-mcp: MCP over stdio for AI agents, forwarded to StageView.
        .executableTarget(name: "stageview-mcp", dependencies: ["StageViewAgent"], path: "Sources/stageview-mcp"),
        .testTarget(name: "StageViewTests", dependencies: ["StageView", "StageViewAgent", "stageview-mcp"],
                    path: "Tests/StageViewTests"),
    ]
)
