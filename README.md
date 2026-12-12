<p align="center">
  <img src="App/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="72" height="72" alt="StageView icon">
</p>

<h1 align="center">StageView</h1>

<p align="center">
  <strong>The open-source studio app for people who record themselves.</strong><br>
  A native macOS app that runs the recording side of a home or small studio: the TV backdrop behind you, a prompter that follows your voice, slides with speaker notes, clean program recordings, and a ready-to-post file when you're done. Everything runs on your Mac.
</p>

<p align="center">
  <a href="https://github.com/superjunaid/stageview-releases/releases/latest"><strong>Download for macOS</strong></a>
  &nbsp;·&nbsp;
  <a href="https://homestudiomastery.com/stageview">Home page</a>
  &nbsp;·&nbsp;
  <a href="#run-from-source">Run from source</a>
</p>

<!-- screenshot: control window in Record mode, with the camera preview, script list and the Record button (suggested file: assets/stageview-control.png) -->

---

Recording yourself well takes more than a camera. You need something on the screen behind you, your words in front of the lens, a way to change slides without looking away, and a recording that is usable before you open an editor.

StageView does the studio part. Editors like [Scarlet](https://github.com/Forward-Future/scarlet) and PodGlue do the editing part. StageView hands them clean, well-named takes, and for quick posts it can finish a take on its own.

---

## How it works

1. **Pick your screens.** Choose which display is the TV or projector behind you and which one sits under the prompter glass. Your control window stays on your main screen.
2. **Load a script.** Write one in the Scripts tab, point StageView at a folder of `.md` or `.txt` files, open a deck (PDF, Keynote or PowerPoint), or pull an episode script from PodGlue.
3. **Record.** Press Record. After a 3-second countdown the prompter follows your voice as you read, and the take is named after the script.
4. **Finish or send.** Star the best take. StageView trims the dead air, sets the loudness, writes captions and makes a vertical version. Or send the take to PodGlue for a full edit.

<!-- screenshot: prompter screen following the voice mid-sentence, with REC timer and self-view (suggested file: assets/stageview-prompter.png) -->

---

## What StageView can do

### Set and screens

- **Three modes:** **Record** (scripts, prompter, camera), **Present** (slides with notes) and **Backdrop** (backgrounds, Go Live, Blackout). Each mode shows only its own library and controls.
- **TV backdrop on a second screen:** full-screen, borderless output on the display you pick, with crossfades between images and videos, Fit or Fill, background blur, background brightness (dim a TV that's brighter than you on camera) and instant Blackout.
- **Preview and Live:** see what's selected next to what is on the TV. Nothing changes until you go live.
- **Display mirroring:** one click puts your main screen on the prompter monitor (to see a Zoom call in the glass) and one click brings the prompter back. Only the prompter display changes.
- **Menu bar mode:** close the control window and StageView keeps running in the menu bar, with the backdrop still on the TV, so you can switch backgrounds, change slides or start recording while another app is in front.

<p align="center"><img src="assets/stageview-backdrop.png" width="560" alt="Backdrop mode: the camera preview with the presenter keyed over a city-view office background, above the Backdrop monitor showing the same background on air."></p>

### Prompter

- **Follows your voice:** on-device speech recognition keeps your place as you read, or use a fixed scrolling pace.
- **Arabic and other right-to-left scripts:** the prompter lays out RTL text from right to left and matches Arabic speech, including common spelling variants.
- **Prompter glass ready:** large self-view, REC timer, clock, countdown, and mirror and flip options for beam-splitter glass.
- **Slides with speaker notes:** open a PDF, Keynote or PowerPoint deck and the prompter shows the current slide, your notes in large text, the next slide and a small self-view. Arrow keys, clickers, the phone and Stream Deck change slides. **Slides Window** opens a window with just the slide, to share in Zoom.
- **See-through prompter screen:** lower **Dimming** and a Zoom window on the prompter screen shows behind the script. **Click-Through** (⌃⌘T, from any app) passes clicks to the window behind, and the script is hidden from screen sharing.
- **Show or hide the prompter from any app** with ⌃⌘P.
- **Scripts library:** write and edit scripts in the app, keep a list of takes per script, and star the best one.

<!-- screenshot: Present mode, prompter showing current slide, speaker notes and next slide (suggested file: assets/stageview-slides.png) -->

### Recording and signal

- **Program recording:** the camera with your on-camera graphics is what you preview and what gets recorded, to `~/Movies/StageView`.
- **Pause and resume** a take (⌥⌘R): one file, no gap, sound and picture in sync, and the prompter holds its place.
- **Continue This Take:** record more and join it onto your last take, without re-encoding.
- **Clean and ISO tracks:** optionally record a clean copy without graphics, ISO tracks (camera alone and microphone alone), and a separate `.m4a` audio file for podcast editing.
- **Green screen fill:** replace a green screen (or the TV behind you) with any background, keyed on your Mac.

<p align="center"><img src="assets/stageview-greenscreen.png" width="760" alt="Green screen before and after: on the left the presenter in front of a small green screen that doesn't fill the frame; on the right the whole frame filled with a digital-rain background, keyed on the Mac."></p>

- **Lower thirds and titles:** one button for lower-third or centered text, on camera or on the backdrop.
- **Signal diagnostics:** see what the camera really delivers (resolution, pixel format, frame rate), pick its best format, and get a warning when frames drop.
- **Framing guides:** rule-of-thirds grid, center lines and an optional centering hint from on-device face detection. Guides show in the preview only, never in a recording.
- **Transcripts and captions:** a `.txt` transcript and `.srt` captions next to each recording, made on your Mac.

### Picture

- **Picture Quality looks** (Settings → Camera): Natural, Broadcast, Warm Studio and Vibrant presets, or your own exposure, contrast, saturation, warmth, tint and mild sharpening, saved per camera.
- **Before and after:** compare against the untouched picture in your preview. Clean and ISO files are never graded.

<!-- screenshot: Picture Quality panel next to the camera preview, with the Signal readout (suggested file: assets/stageview-picture.png) -->

### Web overlays

- **Any browser-source page on your picture:** paste the overlay link you'd give OBS or Ecamm (VOCA captions and graphics, alerts, your own HTML) and show it on the camera, on the TV backdrop, or both. Overlays never reach the clean or ISO files.

### Finishing

- **Ready-to-post file:** starring a best take makes `~/Movies/StageView/Finished/<script title>.mp4`. It trims the dead air before the first word and after the last, cleans up the voice, sets loudness to -14 LUFS (or -16 for podcasts) and writes captions and a transcript. The original take is kept.
- **Vertical 9:16:** a full-height version centred on your face, with captions a few words at a time.
- **Finish All Best Takes:** finishes the first one, waits for you to check it, then does the rest.

### Remote and Stream Deck

- **Phone remote** (off until you turn it on in Settings → Remote): scan a QR code and control the show from any phone browser on the same Wi-Fi. The link carries a private key, and you can turn the remote off or replace the key at any time.
- **Stream Deck:** copy a link for any action (go live, next slide, record, star the best take, change the look and more) into a Stream Deck **Website** action. See [docs/development.md](docs/development.md#remote-api-and-stream-deck-links) for the full list.
- **Keyboard and clickers:** arrow and Page keys work, so most presentation clickers work out of the box.

<!-- screenshot: phone remote in a phone browser next to a Stream Deck (suggested file: assets/stageview-remote.png) -->

### Let AI agents run your studio (MCP)

StageView ships with an [MCP](https://modelcontextprotocol.io) server, so Claude Desktop, Claude Code or any other MCP app on your Mac can check and run a session: start and pause recordings, load a script and roll the prompter, put a background live, black out the backdrop, change slides, the look, the lower third and web overlays, and load PodGlue episodes.

1. In StageView open **Settings → Remote** and turn on **Allow AI agents (MCP)** (off until you turn it on).
2. Click **Copy Claude Desktop Config** or **Copy Claude Code Command** and use it:
   - **Claude Desktop:** Claude → Settings → Developer → Edit Config, add the `stageview` entry to `claude_desktop_config.json`, and restart Claude:

     ```json
     {
       "mcpServers": {
         "stageview": {
           "command": "/Applications/StageView.app/Contents/MacOS/stageview-mcp"
         }
       }
     }
     ```

   - **Claude Code:**

     ```sh
     claude mcp add stageview -- /Applications/StageView.app/Contents/MacOS/stageview-mcp
     ```

   - **Other MCP apps:** add a stdio server whose command is `StageView.app/Contents/MacOS/stageview-mcp`.
3. Keep StageView open while the agent works. Add `--launch` after the helper's path to have it open StageView when it isn't running.

Things to ask:

- "What's StageView doing right now?"
- "Load the lighting script, switch to Record mode and start rehearsing."
- "Put the Capitol background live and show a lower third for Sam Rivera, Host."
- "Start recording. ... Pause. ... Resume. ... Stop and star that take."
- "Black out the backdrop and turn the VOCA overlay off."
- "Load the PodGlue episode about microphones, then after the take, send it to PodGlue."

The tools: `get_status`, `set_mode`, `start_recording`, `stop_recording`, `pause_recording`, `resume_recording`, `continue_last_take`, `star_best_take`, `list_scripts`, `load_script`, `rehearse`, `restart_script`, `show_prompter`, `hide_prompter`, `set_prompter_click_through`, `list_backgrounds`, `go_live`, `next_background`, `previous_background`, `blackout`, `clear_backdrop`, `next_slide`, `previous_slide`, `set_look`, `show_lower_third`, `hide_lower_third`, `set_overlay`, `set_all_overlays`, `list_episodes`, `load_episode_script` and `send_take_to_podglue`. None of them deletes anything, and `send_take_to_podglue` only sends once the agent passes `confirm: true` (it's told to ask you first).

### PodGlue (optional)

- **Connect to PodGlue:** sign in to see your shows and episodes, load episode scripts straight into the prompter (with the guest's name prefilled in the lower third), and **Send take** to upload a recording for editing.
- StageView works fully without PodGlue. Nothing is sent until you sign in.

---

## Privacy

- **Everything stays on your Mac.** Recordings, scripts, slides, looks and settings are local files and preferences.
- **Speech recognition is on-device.** Voice following, transcripts and captions use Apple's on-device speech models (macOS downloads a language model from Apple the first time it's needed). Your audio is not sent anywhere.
- **No telemetry.** StageView has no analytics, crash reporting or tracking.
- **The phone remote is local.** It listens only on your local network, only while it's turned on, and only answers requests that carry your private key. It is plain HTTP, so avoid using it on public Wi-Fi.
- **AI agents only on this Mac, only when you allow them.** With **Allow AI agents (MCP)** on, StageView listens on 127.0.0.1 (this Mac only, never the network) for its helper, which an MCP app runs. Each call carries a key from StageView's preferences, readable only by your user account. The agent itself is whichever AI app you set up, under that app's own privacy terms.
- **PodGlue only when you sign in.** StageView talks to PodGlue only after you connect your account, and only uploads a take when you press **Send take**. Sign-in tokens are kept in your Mac's Keychain.

---

## Requirements

- macOS 14 Sonoma or later, on Apple silicon or Intel.
- Voice following, transcripts, captions and finishing need macOS 26 or later (they use Apple's newest on-device speech models).
- A camera (built-in, USB webcam, or an HDMI camera through a capture card) and a second display for the backdrop or prompter.

## Install

1. Download `StageView.zip` from the [releases page](https://github.com/superjunaid/stageview-releases/releases/latest) and unzip it.
2. Move `StageView.app` to `/Applications`.
3. Open it. Release builds are signed with Developer ID and notarized by Apple, so they open without warnings.

---

## Run from source

You need Apple's Command Line Tools (`xcode-select --install`) or Xcode, with the macOS 26 SDK or later.

```sh
git clone https://github.com/superjunaid/stageview.git
cd stageview
swift build          # debug build
swift test           # run the tests
./build.sh           # universal build/StageView.app and build/StageView.zip
open build/StageView.app
```

`./build.sh` signs with your own Developer ID or Apple Development certificate if you have one, and falls back to ad hoc signing if you don't, so it works on any Mac. With ad hoc signing, macOS may ask for camera and microphone access again after each rebuild. Force ad hoc with `SIGN_IDENTITY=- ./build.sh`.

No camera handy? Play a video file in its place:

```sh
open --env STAGEVIEW_TEST_CAMERA=/path/to/video.mp4 build/StageView.app
```

More in [docs/development.md](docs/development.md): keyboard shortcuts, signing, the remote API and Stream Deck links, and how releases are made.

---

## Contributing

Bug reports, ideas and pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md) first and follow the [Code of Conduct](CODE_OF_CONDUCT.md). To report a security problem, see [SECURITY.md](SECURITY.md).

## License

StageView is released under the [MIT License](LICENSE). © 2026 Humblezone.
