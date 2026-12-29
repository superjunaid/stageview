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

<p align="center"><img src="assets/stageview-control.png" width="800" alt="The control window in Record mode: a list of scripts on the left, the open script in the prompter view, and the Voice, Rehearse and Record controls underneath."></p>

---

Recording yourself well takes more than a camera. You need something on the screen behind you, your words in front of the lens, a way to change slides without looking away, and a recording that is usable before you open an editor.

StageView does the studio part. Editors like [Scarlet](https://github.com/Forward-Future/scarlet) and PodGlue do the editing part. StageView hands them clean, well-named takes, and for quick posts it can finish a take on its own.

---

## How it works

1. **Pick your screens.** Choose which display is the TV or projector behind you and which one sits under the prompter glass. Your control window stays on your main screen.
2. **Load a script.** Write one in the Scripts tab, point StageView at a folder of `.md` or `.txt` files, open a deck (PDF, Keynote or PowerPoint), or pull an episode script from PodGlue.
3. **Record.** Press Record. After a 3-second countdown the prompter follows your voice as you read, and the take is named after the script.
4. **Finish or send.** Star the best take and clean up the mistakes (lines read twice, false starts, long pauses). StageView trims the dead air, sets the loudness, writes captions and makes a vertical version. Or send the take to PodGlue for a full edit.

<!-- screenshot: prompter screen following the voice mid-sentence, with REC timer and self-view (suggested file: assets/stageview-prompter.png) -->

---

## What StageView can do

### Set and screens

- **Three modes:** **Record** (scripts, prompter, camera), **Present** (slides with notes) and **Backdrop** (backgrounds, Go Live, Blackout). Each mode shows only its own library and controls.
- **TV backdrop on a second screen:** full-screen, borderless output on the display you pick, with crossfades between images and videos, Fit or Fill, background blur, background brightness (dim a TV that's brighter than you on camera), slower video playback (75, 50 or 25%) and instant Blackout. Background videos are muted until you turn their sound on.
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

<p align="center"><img src="assets/stageview-slides.png" width="800" alt="Present mode: slide thumbnails on the left, the current slide with its speaker notes in large text, and the next slide."></p>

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

- **Canon camera controls (off until you turn them on):** change ISO, aperture, shutter and white balance on a Canon over USB, from Settings → Camera or the aperture button on the camera preview, while its picture goes over HDMI to your switcher or capture card. Tested with the EOS R; other models connect only when you press Connect. The camera's HDMI picture goes dark for about 5 seconds while StageView connects, so connect before a show.

- **ATEM switcher (off until you turn it on):** see which camera is live and whether the ATEM is recording or streaming, and switch cameras from the camera preview. Needs the ATEM on your network, not Blackmagic's software. Turn on **Record on the ATEM too** and one press of Record starts both, with the same file name. While the ATEM is recording or streaming, StageView won't connect to a Canon. Tested with the ATEM Mini Extreme ISO.

<!-- screenshot: Picture Quality panel next to the camera preview, with the Signal readout (suggested file: assets/stageview-picture.png) -->

### Web overlays

- **Any browser-source page on your picture:** paste the overlay link you'd give OBS or Ecamm (VOCA captions and graphics, alerts, your own HTML) and show it on the camera, on the TV backdrop, or both. Overlays never reach the clean or ISO files.

### Finishing

- **Ready-to-post file:** press Finish (the wand) on a take to make `~/Movies/StageView/Finished/<script title>.mp4`. Starring a best take marks it and makes its cover; turn on "Finish a take as soon as I star it" to finish straight away. It trims the dead air before the first word and after the last, cleans up the voice, sets loudness to -14 LUFS (or -16 for podcasts) and writes captions and a transcript. The original take is kept.
- **Clean Up (mistakes out before Finishing):** press Clean Up (the scissors) on a take read from a script. StageView listens to the take, lines it up with the script and proposes cuts: a line you read again (it keeps your last full read), a false start, an aside that isn't in the script ("hold on, let me redo that") and pauses longer than 1.2 s (shortened to 0.5 s). Each cut shows the words it removes in context, with Before and After buttons to hear the join, and a tick box to keep or undo it. Ad-libs without words like "sorry" or "again" are listed but left in unless you tick them, and a take that's mostly off-script gets no cuts. **Finish with these cuts** makes the finished file from what's kept (one encode, a short crossfade at each join), so the trim, loudness, captions, vertical version and cover all follow the edit. The cuts are saved with the take: Finish (the wand) uses them afterwards and says so, and you can open Clean Up again to change them.
- **Star, Clean Up, Finish:** with "Finish a take as soon as I star it" off (the default), starring makes the cover, then you clean up and finish. With it on, starring runs Clean Up and finishes with every cut it's sure of, and the take shows "Finished with N cuts, review" so you can look them over and undo any.
- **Trailer:** press Trailer (the film icon) on a take with a transcript, or Make a Trailer in the Recording saved bar's menu. StageView picks the moments on this Mac, from what Clean Up keeps: a hook, one to three points, a payoff and maybe a close, whole sentences of 3 to 10 s, about 30 s in all (or 45 s). No AI model picks anything; Apple's on-device model only suggests a title, and the script's title is used when it can't. Play each bite or the whole trailer, reorder, swap a bite for another moment, remove one, change the title and the end card's line, and choose a music file to play quietly under it (or none). **Make Trailer** writes `<script title> (Trailer).mp4` and `<script title> (Trailer, Vertical).mp4` to the Finished folder, with captions, an end card and -14 LUFS sound, in the background, never while recording. Takes with under about 25 s of whole sentences are too short for a trailer.
- **Vertical 9:16:** a full-height version centred on your face, with captions a few words at a time.
- **Cover still:** every starred take also gets `<script title> (Cover).jpg` next to the finished file: a frame where you're facing the camera, sharp, eyes open and not mid-word, picked on this Mac with Apple's Vision. With someone else in the picture it follows you (the face nearest the middle), not them. It comes from the ISO camera file or clean copy when the take has one, so there's no look or graphics on it, and otherwise from the recording itself.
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

The tools: `get_status`, `set_mode`, `start_recording`, `stop_recording`, `pause_recording`, `resume_recording`, `continue_last_take`, `star_best_take`, `get_take_cover`, `get_take_cleanup`, `get_take_trailer_plan`, `list_scripts`, `load_script`, `rehearse`, `restart_script`, `show_prompter`, `hide_prompter`, `set_prompter_click_through`, `list_backgrounds`, `go_live`, `next_background`, `previous_background`, `blackout`, `clear_backdrop`, `next_slide`, `previous_slide`, `set_look`, `show_lower_third`, `hide_lower_third`, `set_overlay`, `set_all_overlays`, `list_episodes`, `load_episode_script` and `send_take_to_podglue`. None of them deletes anything, and `send_take_to_podglue` only sends once the agent passes `confirm: true` (it's told to ask you first).

### PodGlue (optional)

- **Connect to PodGlue:** sign in to see your shows and episodes, load episode scripts straight into the prompter (with the guest's name prefilled in the lower third), and **Send take** to upload a recording for editing.
- **The episode beside your script:** its guest (photo, name, headline), stage and notes, and its takes in PodGlue with their length and date. **Use as Episode Video** picks the take the episode uses; if it already has a video, you're asked before it's replaced.
- **Edit the script and save it back:** the pencil by the open episode (or a double-click in the list) opens its script with its sections, notes and cues in place. If someone changed it in PodGlue meanwhile, you see both versions and choose. Not while recording.
- **Send finished to PodGlue:** under a finished take, uploads the finished video and its vertical version with captions, for editors to start from. They're listed apart from raw takes, and the episode's video stays as it is.
- **One finishing preset:** signed in, Finishing uses the loudness, high-pass and caption style PodGlue uses. A loudness you pick in Settings always wins.
- **What happens after Send:** the Recording saved bar follows the take (transcribing, ready, or why the transcript didn't start) and opens the episode in PodGlue. Tick **Last take: move to Post-Prod** to move the episode on once the take is in (off by default, in Settings → PodGlue); it never moves back.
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
