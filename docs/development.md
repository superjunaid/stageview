# Developing StageView

Notes for building, testing and releasing StageView. For what the app does, see the [README](../README.md).

## Layout

| Path | What's there |
|---|---|
| `Sources/StageView/` | The app: SwiftUI views and `ObservableObject` controllers (camera, recorder, prompter, remote, finishing, PodGlue client, agent server) |
| `Sources/StageViewAgent/` | Shared by the app and the MCP helper: the agent tool catalog, JSON-RPC handling, fuzzy matching and the loopback link |
| `Sources/stageview-mcp/` | The MCP helper (`StageView.app/Contents/MacOS/stageview-mcp`): MCP over stdio, forwarded to StageView |
| `Tests/StageViewTests/` | XCTest suite. Hardware-free: camera formats, looks, framing, signal health and the PodGlue client are tested as plain values or against `MockHTTP` |
| `App/` | `Info.plist`, entitlements and the app icon |
| `build.sh` | Builds a universal `build/StageView.app` with the Command Line Tools only |
| `scripts/` | Release and maintainer scripts (see below) |
| `StageView.xcodeproj` | Optional Xcode project for debugging in Xcode; `swift build` and `build.sh` don't need it |

## Building

Only Apple's Command Line Tools are needed (`xcode-select --install`), not Xcode. The code uses the macOS 26 SDK (on-device `SpeechAnalyzer`), while still running on macOS 14 and later.

```sh
swift build     # debug build, should finish with no warnings
swift test      # the test suite
./build.sh      # universal (arm64 + x86_64) build/StageView.app and build/StageView.zip
```

`build.sh` also builds the MCP helper and puts it in `StageView.app/Contents/MacOS/stageview-mcp`, signed before the app (nested code). The Xcode project builds the app only.

### Signing

`build.sh` picks a signing identity from your login keychain, in this order:

1. `SIGN_IDENTITY` from the environment, if set (`SIGN_IDENTITY=- ./build.sh` forces ad hoc).
2. The first `Developer ID Application: ...` certificate.
3. The first `Apple Development: ...` certificate.
4. Ad hoc (`-`), when there's no certificate at all.

With a real certificate the app is signed with the hardened runtime and `App/StageView.entitlements` (camera, microphone, Apple Events for Keynote), so macOS treats every build as the same app and keeps its camera and microphone permission. Ad hoc builds run fine on the Mac that built them, but macOS may ask for permission again after each rebuild, and they can't be notarized or shared with other Macs without Gatekeeper warnings. The app is not sandboxed.

Shipping your own build of a fork? Change the bundle identifier (`com.podglue.stageview` in `build.sh` and `StageView.xcodeproj`) so it doesn't collide with official StageView releases.

### Testing without a camera

Play a video file in place of the camera:

```sh
open --env STAGEVIEW_TEST_CAMERA=/path/to/video.mp4 build/StageView.app
```

### Checking cover stills on real takes

The cover picker's tests use made-up measurements. To see what it picks on your own recordings
(nothing is copied into the repository), point the footage test at them:

```sh
STAGEVIEW_COVER_FILES="/path/take one.mov|/path/take two.mov" STAGEVIEW_COVER_OUT=/tmp/covers \
  swift test --filter TakeCoverFootageTests
```

It prints what Vision measured and why the frame won, and writes `<name> (Cover).jpg` to the
output folder. Add `STAGEVIEW_COVER_FINISH=1` to finish each take first and pick from the part
that's kept, as starring a take does.

### Checking Clean Up on real takes

Clean Up's planner (`Cleanup.swift`) is tested on made-up transcripts, and its cutting on a generated
movie. To see what it proposes for one of your own takes (nothing is copied into the repository):

```sh
STAGEVIEW_CLEANUP_TAKE="/path/take.mov" STAGEVIEW_CLEANUP_SCRIPT="/path/script.md" STAGEVIEW_CLEANUP_OUT=/tmp/cleanup \
  swift test --filter CleanupFootageTests
```

It prints each proposed cut with the words around it and keeps the take's words in the output folder
(so the next run doesn't listen again). Add `STAGEVIEW_CLEANUP_FINISH=1` to finish the take with the
cuts and print where each join lands in the finished file.

How it works: the transcript's words are lined up with the script's spoken words (headings and `>`
notes left out, folded like voice following, numbers matched to their words) by a cheapest-path
alignment that lets the reader go back, skip, misread or ad-lib. Going back over words already read is
a retake when the new read covers what the earlier try said; the earlier try is cut and the last read
kept. Words the alignment couldn't place that end by saying again the words just before (or that match
the start of the line read next) are false starts. Unplaced words between script reads for more than
1.5 s are asides: ticked when they have words like "sorry", "again" or "let me", listed but unticked
otherwise. Pauses over 1.2 s between kept words become 0.5 s. Cuts never fall inside a word and leave
at most a quarter second of silence each side of a join. The plan is kept with the take in takes.json
(`cleanup`, optional, so older files load) and the take's words in Application Support/StageView/Transcripts.

### Checking trailers on real takes

Trailers (`Trailer.swift` picks and plans, `TrailerTitle.swift` names, `TrailerRender.swift` makes the
files) are tested on made-up transcripts and a generated movie. To make one from your own take (nothing
is copied into the repository):

```sh
STAGEVIEW_TRAILER_TAKE="/path/take.mov" STAGEVIEW_TRAILER_SCRIPT="/path/script.md" STAGEVIEW_TRAILER_OUT=/tmp/trailer \
  STAGEVIEW_TRAILER_RENDER=1 swift test --filter TrailerFootageTests
```

It prints the best candidates for each role, the plan's bites with their cut points and alternatives,
and the title (and whether Apple's on-device model gave it). With `STAGEVIEW_TRAILER_RENDER=1` it writes
`(Trailer).mp4` and `(Trailer, Vertical).mp4`, prints where each join lands, and transcribes the trailer
so the joins can be read. `STAGEVIEW_TRAILER_LENGTH=45` plans the longer one, `STAGEVIEW_TRAILER_MUSIC`
adds a music bed, and leaving out the script uses the whole take.

How it works: no model picks anything. The take's timed words (numbers the transcriber split joined
again, PodGlue's rule) are cut into whole sentences by their punctuation, only inside the parts Clean Up
keeps (the reviewed plan, or a new one with its confident cuts); a sentence with a cut in it, or said
again later, is left out. Runs of one to three sentences lasting 3 to 15 s are candidates, scored on
plain signals: standing alone (not opening on "and", "so", "but", "well", or "it", "that", "this"
pointing back), the strength of feeling (NaturalLanguage), words that pull you in and questions to the
viewer, numbers and names, payoff phrases ("that's why", "the truth is") favoured late in the talk,
length, and sign-offs ruled out. PodGlue's solo rules build the trailer: the hook, then one to three
points as they come in the take, a payoff from the second half when there's one, and a close from the
end only when it lands and fits; roles never go backwards; bites at least 15 s apart; about 30 s within
15% (45 s grows the points and payoff into the next sentence); optional bites dropped to fit, never
padded. Up to two alternatives per bite are kept for swapping. Cuts sit in measured quiet (a gap of
150 ms or more, 100 ms before speech, 150 ms after) or at the word boundary with a 12 ms fade, never
outside the kept part. Apple's on-device model (macOS 26, Foundation Models) only suggests the title,
with five seconds to answer; when it's unavailable, doesn't have the language or refuses, the script's
title is used. The render puts the bites' picture together from the take (no decode), builds the sound
once (80 Hz high-pass, levelled bites, 12 ms fades, the optional music at -17.5 dBFS ducked 13 dB under
speech, -14 LUFS with peaks under -1.5 dBTP) and encodes each shape once, with three-word captions that
never cross a bite and a 2.6 s end card. The plan is kept with the take in takes.json (`trailer`, optional).

### App icon

Edit `scripts/make-icon.swift` and run:

```sh
swift scripts/make-icon.swift App/Assets.xcassets/AppIcon.appiconset
```

### Version

`VERSION` in `build.sh` is the marketing version; keep it in sync with `MARKETING_VERSION` in `StageView.xcodeproj`. The build number (`CFBundleVersion`) is the commit count by default; set `BUILD_NUMBER` to override it, for example `BUILD_NUMBER=120 ./build.sh`. It must only go up between releases.

## Canon camera controls

`CanonProtocol.swift` holds the messages, setting codes and the conversation with a camera (`CanonSession`),
with no USB in it, so `CanonCameraTests` runs it against a pretend camera. `CanonCamera.swift` sends the
messages with Apple's ImageCaptureCore (`requestSendPTPCommand`). Canon's SDK isn't used.

Measured on an EOS R with its HDMI picture going to a switcher:

- The picture is dark while a Mac is connected without having taken control (`SetRemoteMode` 1), and
  comes back once it has. So control is the first command, and it's held until the camera is let go.
- The first command takes about 4 seconds to be answered, which is how long the picture stays dark.
- Letting go is `SetRemoteMode` 0, `SetRemoteMode` 1, `SetEventMode` 0, then closing the session. The
  picture stayed on after that.
- ImageCaptureCore finds no camera from a program started over SSH. Open the app in the logged-in
  session instead (`open StageView.app`).

A model counts as tested (`CanonModel.tested`) once this has been checked on a real one. Others wait for
Connect. StageView never connects to a camera while it's recording.

## ATEM switcher

`AtemProtocol.swift` holds the packets, the status StageView shows and the conversation (`AtemLink`), with
no networking, so `AtemTests` runs it against a pretend switcher. `AtemSwitcher.swift` carries it over UDP
port 9910 with Network.framework.

- Blackmagic doesn't publish this protocol. It follows
  [sofie-atem-connection](https://github.com/Sofie-Automation/sofie-atem-connection) (MIT), checked against an
  ATEM Mini Extreme ISO. A firmware update could change it.
- Blackmagic's own SDK isn't used: its library only loads with library validation turned off.
- Every numbered packet gets a receipt. Commands are sent again with the same number until the ATEM has
  them, so a lost packet can't switch twice, and they're dropped, not replayed, when the connection is lost.
- The ATEM sends its streaming key to everything that connects. `AtemBlock.read` drops it.

Recording together (`AtemRecording`): the ATEM is given the file name in the last second of the countdown,
and told to record once it reports that name back. It's stopped only if StageView started it. File names
have no dots then, because the ATEM drops what follows one as an extension. A problem on the ATEM is shown by
the Record button and never holds up StageView's own recording.

To read a real switcher for 12 seconds without sending it any commands:

```sh
STAGEVIEW_ATEM=192.168.1.50 swift test --filter testRealSwitcher
```

## Continuous integration

`.github/workflows/ci.yml` runs `swift build` and `swift test` on every pull request, on a GitHub-hosted macOS runner, with no secrets.

`.github/workflows/release.yml` is a draft, manual-only (`workflow_dispatch`) release workflow that would build, sign with the Developer ID certificate and notarize with an App Store Connect API key. It does nothing until a maintainer adds the secrets listed at the top of the file and removes its guard. Releases are made locally for now (below).

## Releases (maintainers only)

StageView is distributed directly (Developer ID + notarization), not through the Mac App Store. These scripts need the maintainer's Apple Developer account and aren't needed to build or contribute:

- `scripts/release.sh` builds with `build.sh`, checks it's signed with Developer ID, notarizes it with `notarytool`, staples the ticket and zips it. See the comments at the top for the one-time keychain setup.
- `scripts/publish.sh notes.md` creates the GitHub release and uploads the zip to the public downloads repository that the website links to.
- `scripts/install-remote.sh user@host` copies a build to another Mac over ssh and installs it, refusing while StageView is recording there (quitting mid-take cuts the recording short).

## Keyboard shortcuts

| Key | Action |
|---|---|
| Return | Go live with the selected background |
| → / Page Down | Next background (next slide in Present with a deck open) |
| ← / Page Up | Previous background (previous slide in Present with a deck open) |
| Space | Play / pause video |
| R | Restart video |
| B or . | Blackout on/off |
| T | Lower third on/off |
| P | Rehearse (prompter start / pause) |
| ↑ / ↓ | Prompter back / ahead a little |
| [ / ] | Prompter slower / faster (Timed) |
| ⌘1 / ⌘2 / ⌘3 | Record / Present / Backdrop mode |
| ⌘R | Start / stop recording |
| ⌥⌘R | Pause / resume recording |
| ⌘⌫ | Clear backdrop |
| ⇧⌘O | Turn backdrop off / on (the same as Screen = None) |
| ⇧⌘R | Phone Remote & Stream Deck (Settings → Remote) |
| ⇧⌘C | Camera preview |
| ⇧⌘P | Prompter window |
| ⌃⌘P | Show/hide prompter (works from any app, e.g. with Zoom in front) |
| ⌃⌘M | Mirror main screen to prompter |
| ⌃⌘T | Prompter click-through on/off (works from any app while the prompter is see-through) |

Arrow and Page keys mean most presentation clickers work out of the box.

## Remote API and Stream Deck links

## Phone remote

Open **Show → Phone Remote & Stream Deck…** (⇧⌘R, or Settings → Remote), switch the remote on and scan the QR code. The link carries a private
key, so others on the network can't control your screen. macOS may ask to allow incoming
connections the first time; click **Allow**. The remote runs on port 8686.

In the same panel, the switch turns the remote off entirely (nothing listens on the network until
you turn it back on), and **New Key…** replaces the access key so old links and Stream Deck keys
stop working. The remote is plain HTTP on your local network: fine at home or in the studio, but
avoid using it on public Wi-Fi.
### Stream Deck

In Settings → Remote, open **Stream Deck links**, copy a link and add it to a Stream Deck **Website** action with
"GET request in background" on. Actions: `go`, `next`, `prev`, `blackout`, `text`, `record`, `record-pause&state=on|off|toggle` (pause or resume the recording),
`clear`, `prompter`, `prompter-restart`, `script-next`, `script-prev`, `faster`, `slower`, `best`, `finish-all`, `finish-approve`, `grid`, `center-lines`, `centering`, `look-off`, `mirror&state=on|off|toggle`,
`prompter-screen` (show/hide the prompter), `slide-next`, `slide-prev`, `prompter-clickthrough&state=on|off|toggle`,
`prompter-opacity&value=0-100` (the prompter screen's dimming; `target=screen` is optional, and `target=floating` is accepted and ignored since the floating prompter was dropped),
`look&name=<preset>` (natural, broadcast, warm-studio, vibrant) for a software look,
`overlays&state=on|off|toggle` (every web overlay at once), `overlay&name=<overlay name>&state=on|off|toggle` (one web overlay;
`overlay` without a name is still the lower third), and
`live&name=<background name>` for a specific background.

The remote's state (`/api/state`) includes `webOverlays`: the all-overlays switch (`on`) and each overlay's `name`, `enabled`,
`showing`, `target`, `opacity` and `status` (`off`, `loading`, `live` or `failed`, with the reason in `message`).
### Web overlays (VOCA and other browser sources)

Tools like VOCA (live captions with speaker names and colours, translation, voice-triggered lower thirds and graphics),
Streamlabs alerts or your own HTML page give you a **browser-source URL**: a web page with a transparent background, meant
for OBS, Ecamm Live or mimoLive. StageView can show that page itself, so what you see and record includes it.

1. In VOCA (or the other tool), copy the overlay's browser-source URL. VOCA serves it from this Mac, so it looks like
   `http://localhost:…/…`; local network addresses (`192.168.…`, `name.local`) work too.
2. In StageView open **Settings → Overlays**, click **Add Overlay** and paste the URL, then press Return (or **Load**).
   **File…** uses an HTML file on this Mac instead.
3. Pick where it shows: **Camera** (the preview and the program recording), **Backdrop** (the screen behind you, over
   the live background) or **Both**.
4. Check the status next to the name: **Loading**, **Live**, or **Failed** with the reason. A page that can't be reached
   (VOCA not open yet) is tried again after 1, 2, 4, 8, 16 and then every 30 seconds, so it appears once VOCA is running.
   **Reload** loads it again from the start.

Each overlay also has an **opacity**, its place on the camera picture (**Above lower third**, the default so captions sit
on top, or **Below lower third**), a **frame rate** for the camera picture (15, 24 or 30 fps, 30 by default) and
**Custom CSS** added to the page (it starts with OBS's default, `body { background-color: rgba(0, 0, 0, 0); margin: 0px auto; overflow: hidden; }`).
Up to four overlays; most people use one.

- The **Overlays** button by Record (there once an overlay is set up), **Show → Show Web Overlays**, the phone remote and
  `overlays&state=` show or hide them all; `overlay&name=VOCA&state=on|off|toggle` switches one. Settings → Remote →
  Stream Deck links lists both kinds, by name. These are plain GET links, so anything that can call a URL on a trigger can use them.
- The monitors show **OVERLAY** while one is showing on that picture.
- Camera overlays are in the preview, the prompter's self-view and the program recording. The **clean copy and ISO files never have them.**
- Pages are laid out 1920 wide (like a 1920×1080 browser source) and drawn at the camera's resolution. They're muted and
  can't be clicked. Settings → Camera → Advanced shows what they cost (**Web overlays**: snapshot time and what compositing
  adds per frame). On an Apple silicon Mac a 1080p overlay adds about 0.2 ms per frame to the program; taking each frame
  of the page happens off the camera's queue.
- Only `http`, `https` and files you pick. Plain `http` is allowed for local addresses only (App Transport Security's
  local networking exception); anything on the internet needs `https`.

### StageView's picture in Ecamm Live

StageView has no virtual camera or NDI output. To bring its program (camera, look, green screen, lower third and web
overlays) into Ecamm Live today, open **Show → Camera Preview…** (⇧⌘C), make that window the size you want, and add it
in Ecamm Live as a shared window (Ecamm's screen and window sharing). That window shows the program as it's recorded,
except while you hold **Before** in Picture Quality, which shows the picture without the look there. Use the Camera
window rather than the prompter, whose self-view is mirrored. The backdrop is a full-screen window on its own display,
so it can be shared the same way.

## PodGlue

The optional PodGlue client lives in `PodGlue*.swift`. It signs in with OAuth 2.0 authorization code + PKCE through the `stageview://oauth/callback` URL scheme, using the public client id in `Info.plist` (`PodGlueClientID`; it is not a secret). Tokens go in the Keychain. If the client id is empty, everything PodGlue stays hidden. Tests use `MockHTTP` and never reach the network.

`PodGlueTakes.swift` has the episode's takes and what happens after Send. Choosing the episode's video reads the takes and the episode again right before asking and again before writing, because `choose-take` replaces whatever is there. A sent take's status is asked for only while its Recording saved bar is on screen and it's still transcribing (after 5, 10, 20, 40, then every 60 seconds), and never during a recording.

`PodGlueScriptEditor.swift` edits an episode's script block by block, so what can't be edited goes back as it came, and saves it with the version it was read at (`409 script_changed` shows both). `PodGlueFinished.swift` sends finished files through the same uploader as raw takes; while one is uploading, Finishing won't write over it, and a file made again since an interrupted send starts a new upload.

`FinishingPreset.swift` reads PodGlue's finishing preset at launch and after signing in, checks every value, and keeps the last good one for offline. Any version is used as long as its values pass `isUsable`, so PodGlue can change the preset without a StageView release. The built-in values are used when signed out or when there's no usable preset yet. Trailers keep their own fixed sound. Finishing doesn't enforce `maxLines` or change the picture's size: 1080 by 1920 is the only one accepted.

## AI agents (MCP)

**Settings → Remote → Allow AI agents (MCP)** (off by default) lets MCP clients on this Mac run StageView. Setup is in the [README](../README.md#let-ai-agents-run-your-studio-mcp).

How it fits together:

- **`stageview-mcp`** is a small helper in the app bundle that an MCP client starts as a stdio server. It speaks JSON-RPC 2.0, one message per line: the `initialize` handshake (protocol versions 2024-11-05 to 2025-11-25), the stateless 2026-07-28 requests (`server/discover`, version and client capabilities in each request's `_meta`), `ping`, `tools/list`, `tools/call`, `resources/list` and `resources/read` (`stageview://status`). It lists the tools itself, so a client sees them even before StageView is open, and checks each call's arguments against the tool's schema before forwarding it.
- **StageView** listens for the helper on `127.0.0.1:8687` only (`AgentServer`), and only while the setting is on, whether or not the phone remote is on. Each call is `POST /mcp/call` with `{"tool": ..., "arguments": {...}}` and the header `X-StageView-Agent-Key`. Requests with an `Origin` header (web pages) are refused.
- **The key** is made by StageView (`agentKey` in its preferences, next to `agentsEnabled`) and read by the helper, which runs as the same user. It isn't the phone remote's key and never appears in a client's config. For development, `STAGEVIEW_MCP_PORT` and `STAGEVIEW_MCP_KEY` override the port and key, and `--launch` (or `STAGEVIEW_MCP_LAUNCH=1`) opens StageView when it isn't running.
- **Tools** are defined once, in `AgentCatalog` (`Sources/StageViewAgent`). `AgentToolRunner` carries them out through `StudioControl`, which `LiveStudio` implements with the same controller methods the buttons, menus and remote use. Nothing deletes files; `send_take_to_podglue` needs `confirm: true`.

Try the helper by hand with StageView running and the setting on:

```sh
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_status"}}' \
  | build/StageView.app/Contents/MacOS/stageview-mcp
```
