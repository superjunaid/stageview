import Foundation
import StageViewAgent

// stageview-mcp: an MCP server on stdio for AI agents (Claude Desktop, Claude Code, any MCP
// client). It lists StageView's tools itself and forwards each call to the running StageView
// on 127.0.0.1. Only MCP messages go to stdout; notes go to stderr.
//
//   stageview-mcp            forward to StageView (it must be open, with AI agents allowed)
//   stageview-mcp --launch   also open StageView when it isn't running (or STAGEVIEW_MCP_LAUNCH=1)

let environment = ProcessInfo.processInfo.environment
let arguments = CommandLine.arguments.dropFirst()

if arguments.contains("--help") || arguments.contains("-h") {
    FileHandle.standardError.write(Data("""
        stageview-mcp: lets AI agents run StageView over MCP (stdio).
        Add it to your MCP client as a stdio server with this file as the command.
        In StageView, turn on Settings → Remote → Allow AI agents (MCP).
        Options: --launch  open StageView if it isn't running.

        """.utf8))
    exit(0)
}

let port = environment[AgentLink.portEnvironment].flatMap(UInt16.init) ?? AgentLink.defaultPort
let wantsLaunch = arguments.contains(AgentLink.launchArgument) || environment[AgentLink.launchEnvironment] == "1"

/// StageView.app/Contents/MacOS/stageview-mcp → StageView.app, else StageView by bundle id.
func launchStageView() -> Bool {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = app.pathExtension == "app" ? ["-g", app.path] : ["-g", "-b", AgentLink.preferenceDomains[0]]
    do {
        try process.run()
        process.waitUntilExit()
        FileHandle.standardError.write(Data("stageview-mcp: opening StageView\n".utf8))
        return process.terminationStatus == 0
    } catch {
        return false
    }
}

let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
let forwarder = HTTPAgentForwarder(port: port, setup: { AgentSetup.read() },
                                   launch: wantsLaunch ? launchStageView : nil)
let server = MCPServer(forwarder: forwarder, version: version)

// One JSON-RPC message per line; exit when stdin closes.
setvbuf(stdout, nil, _IOLBF, 0)
while let line = readLine(strippingNewline: true) {
    if let reply = server.handle(line: line) {
        FileHandle.standardOutput.write(Data((reply + "\n").utf8))
    }
}
