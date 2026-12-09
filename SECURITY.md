# Security policy

## Reporting a vulnerability

Please report security problems privately, not in a public issue, discussion or pull request.

Use GitHub's private vulnerability reporting: open the **Security** tab of this repository and click **Report a vulnerability**. Only the maintainers can see the report. Please include:

- what you found and what an attacker could do with it,
- steps to reproduce (a proof of concept if you have one),
- the StageView version (StageView menu, About StageView) and your macOS version.

We'll acknowledge your report within a few days, keep you updated while we work on a fix, and credit you in the release notes if you'd like.

## Supported versions

Security fixes go into the latest release. Please update to the [newest version](https://github.com/superjunaid/stageview-releases/releases/latest) before reporting.

## Scope

Areas we especially care about:

- **The phone remote** (`RemoteServer.swift`): an HTTP server on the local network, protected by a per-install access key. Anything that lets someone on the same network control StageView without the key, read the key, or reach files is in scope.
- **The AI agent server and its MCP helper** (`AgentServer.swift`, `Sources/stageview-mcp`): a loopback-only (127.0.0.1) HTTP endpoint, off by default, protected by a separate agent key in StageView's preferences. Anything that lets another machine, a web page, or a call without the key reach it, or lets an agent delete or read files through it, is in scope.
- **PodGlue sign-in and uploads** (`PodGlueAuth.swift`, `PodGlueUpload.swift`): OAuth with PKCE, tokens in the Keychain.
- **Files StageView opens:** scripts, slides (PDF, Keynote, PowerPoint) and media.

The remote is plain HTTP by design and is documented as unsuitable for public Wi-Fi; reports that only restate that are out of scope.
