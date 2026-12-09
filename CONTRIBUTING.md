# Contributing to StageView

Thanks for helping make StageView better. Bug reports, ideas, docs fixes and code are all welcome.

## Before you start

- **Bugs:** open an issue with the bug report template. Include your macOS version, Mac model, camera or capture device, and the steps to reproduce.
- **Features:** open a feature request (or start a Discussion) before writing code, so we can agree on the idea and where it fits. StageView keeps the control window simple on purpose; a short description of the job you're trying to do helps more than a design.
- **Security problems:** don't open a public issue. See [SECURITY.md](SECURITY.md).

## Building

You need Apple's Command Line Tools (`xcode-select --install`) or Xcode, with the macOS 26 SDK or later. Xcode itself is optional.

```sh
swift build    # debug build
swift test     # tests
./build.sh     # universal build/StageView.app, signed ad hoc if you have no certificate
```

No camera? `open --env STAGEVIEW_TEST_CAMERA=/path/to/video.mp4 build/StageView.app` plays a video in its place. More in [docs/development.md](docs/development.md).

## Code style

- **SwiftUI with `ObservableObject`s.** State lives in `ObservableObject` classes with `@Published` properties (see `ShowController`, `CameraController`, `ScriptLibrary`), passed to views as `@ObservedObject` / `@EnvironmentObject`. Don't use the `@Observable` macro, and don't keep app state in `@State`; follow the patterns already in the file you're changing.
- **Keep logic testable.** Put decisions in plain values and pure functions (like `Signal.swift`, `Framing.swift`, `Look.swift`) and keep AVFoundation, Core Image and UI code thin around them.
- **Keep `swift build` warning-free.** A pull request that adds a compiler warning won't be merged.
- **Match the surrounding code.** Short comments that explain why, plain English in UI text, no new dependencies without discussing them first (StageView has none today).
- **Respect the recording.** Nothing should interrupt, drop frames from or corrupt a take in progress. Changes to the camera, compositor or recorder paths need extra care and a note in the PR on how you tested them.
- **Privacy stays the default.** No telemetry, no network calls outside the optional PodGlue client, the local phone remote and the loopback-only agent server.

## Tests

- **Tests are required.** New behavior and bug fixes come with tests in `Tests/StageViewTests`. Tests must not need a camera, a second display, network access or user permissions; use plain values or `MockHTTP` (see the existing tests).
- `swift test` must pass before you open a pull request. CI runs `swift build` and `swift test` on every PR.
- If something can only be checked by hand (a camera, a capture card, a prompter glass), say what you checked in the PR.

## Pull requests

1. Fork the repository and branch off `main`.
2. Keep the change focused: one fix or feature per pull request.
3. Run `swift build` (no warnings) and `swift test`.
4. Update the README or `docs/` if the change affects what users see or how to build.
5. Open the pull request and fill in the template.

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE).

## Releases

Signed and notarized releases are made by the maintainers (`scripts/release.sh`, `scripts/publish.sh`). You don't need an Apple Developer account to contribute.
