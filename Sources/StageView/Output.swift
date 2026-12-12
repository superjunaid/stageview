import AppKit
import AVFoundation
import SwiftUI

/// What the audience sees. Used both in the output window and as the live preview.
struct OutputView: View {
    @EnvironmentObject var show: ShowController
    /// The backdrop screen itself (its web overlays are live pages), not the monitor.
    var onScreen = false

    var body: some View {
        MediaCanvas(item: show.blackout ? nil : show.live,
                    image: show.liveImage,
                    player: show.player,
                    fill: show.fill,
                    blur: show.backgroundBlur,
                    brightness: show.backgroundBrightness)
            .overlay {
                BackdropWebOverlays(overlays: show.webOverlays, order: .belowLowerThird, onScreen: onScreen, blackout: show.blackout)
            }
            .overlay {
                if show.overlayTarget == .backdrop, show.overlayVisible, !show.blackout,
                   !(show.overlayTitle.isEmpty && show.overlaySubtitle.isEmpty) {
                    TextOverlayView(title: show.overlayTitle,
                                    subtitle: show.overlaySubtitle,
                                    style: show.overlayStyle)
                        .transition(.opacity)
                }
            }
            .overlay {
                BackdropWebOverlays(overlays: show.webOverlays, order: .aboveLowerThird, onScreen: onScreen, blackout: show.blackout)
            }
            .animation(.easeInOut(duration: 0.3), value: show.overlayVisible)
            .animation(.easeInOut(duration: 0.3), value: show.overlayStyle)
    }
}

/// Black frame showing one image or video, crossfading when the item changes.
struct MediaCanvas: View {
    let item: MediaItem?
    let image: NSImage?
    let player: AVPlayer
    let fill: Bool
    /// 0–1. Scaled to the frame's height, so a small preview blurs as much as the TV does.
    var blur: Double = 0
    /// 0.2–1. Images are dimmed here; live video is dimmed frame by frame in the video composition.
    var brightness: Double = 1

    var body: some View {
        Color.black
            .overlay {
                if let item {
                    GeometryReader { geo in
                        content(for: item, blurRadius: blur * 0.04 * geo.size.height)
                            .frame(width: geo.size.width, height: geo.size.height)
                    }
                    .id(item.id)
                    .transition(.opacity)
                }
            }
            .clipped()
            .animation(.easeInOut(duration: 0.3), value: item?.id)
    }

    @ViewBuilder
    private func content(for item: MediaItem, blurRadius: CGFloat) -> some View {
        switch item.kind {
        case .image:
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: fill ? .fill : .fit)
                    .blur(radius: blurRadius, opaque: true)
                    .overlay { Color.black.opacity(1 - BackdropDimming.clamp(brightness)) }
            }
        case .video:
            // Live video is blurred frame by frame in ShowController's video composition.
            PlayerView(player: player, fill: fill)
        }
    }
}

/// Text sized relative to the frame, so the small preview matches the real output.
struct TextOverlayView: View {
    let title: String
    let subtitle: String
    let style: OverlayStyle

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            switch style {
            case .lowerThird:
                VStack(alignment: .leading, spacing: h * 0.008) {
                    if !title.isEmpty {
                        Text(title).font(.system(size: h * 0.05, weight: .bold))
                    }
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.system(size: h * 0.032, weight: .medium)).opacity(0.85)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, h * 0.035)
                .padding(.vertical, h * 0.022)
                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: h * 0.012))
                .padding(.leading, geo.size.width * 0.05)
                .padding(.bottom, h * 0.08)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            case .centered:
                VStack(spacing: h * 0.025) {
                    if !title.isEmpty {
                        Text(title).font(.system(size: h * 0.09, weight: .bold))
                    }
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.system(size: h * 0.045, weight: .medium)).opacity(0.9)
                    }
                }
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: h * 0.01)
                .padding(geo.size.width * 0.08)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black.opacity(0.45))
            }
        }
    }
}

struct PlayerView: NSViewRepresentable {
    let player: AVPlayer
    let fill: Bool

    func makeNSView(context: Context) -> PlayerNSView { PlayerNSView(player: player) }

    func updateNSView(_ view: PlayerNSView, context: Context) {
        view.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }
}

final class PlayerNSView: NSView {
    let playerLayer = AVPlayerLayer()

    init(player: AVPlayer) {
        super.init(frame: .zero)
        playerLayer.player = player
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer = playerLayer
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// A window that fills a whole screen (the backdrop, the prompter), or a normal window when
/// there's only one display so it doesn't cover the controls.
final class ScreenWindowController {
    private let title: String
    private let content: () -> AnyView
    private var window: NSWindow?
    private var windowed = false

    init(title: String, content: @escaping () -> AnyView) {
        self.title = title
        self.content = content
    }

    func present(on screen: NSScreen, windowed: Bool, style: ScreenPrompterStyle? = nil) {
        if window == nil || self.windowed != windowed {
            window?.orderOut(nil)
            window = makeWindow(windowed: windowed)
            self.windowed = windowed
        }
        guard let window else { return }
        if windowed {
            if !window.isVisible {
                let size = CGSize(width: 960, height: 540)
                let origin = CGPoint(x: screen.visibleFrame.maxX - size.width - 40,
                                     y: screen.visibleFrame.maxY - size.height - 40)
                window.setFrame(CGRect(origin: origin, size: size), display: true)
            }
            window.orderFront(nil)
        } else {
            if let style { apply(style, to: window) }
            window.setFrame(screen.frame, display: true)
            window.orderFrontRegardless()
        }
    }

    /// Opaque above the menu bar (as always), or see-through at floating level so a Zoom window
    /// behind it on that screen shows through.
    private func apply(_ style: ScreenPrompterStyle, to window: NSWindow) {
        window.isOpaque = style.opaque
        window.backgroundColor = style.opaque ? .black : .clear
        window.level = style.floatingLevel ? .floating : Self.aboveMenuBar
        window.ignoresMouseEvents = style.ignoresMouse
        window.sharingType = style.hiddenFromSharing ? .none : .readOnly
    }

    private static var aboveMenuBar: NSWindow.Level { NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 1) }

    func hide() {
        window?.orderOut(nil)
    }

    private func makeWindow(windowed: Bool) -> NSWindow {
        let style: NSWindow.StyleMask = windowed ? [.titled, .resizable, .miniaturizable] : [.borderless]
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
                              styleMask: style, backing: .buffered, defer: false)
        window.title = title
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: content())
        hosting.sizingOptions = []
        window.contentView = hosting
        if !windowed {
            // Above the menu bar so the external display is pure output.
            window.level = Self.aboveMenuBar
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.hasShadow = false
        }
        return window
    }
}

/// The prompter screen: a big self-view of the program so the person on camera can check
/// framing, with the recording status, a clock and the countdown, readable from the desk.
struct PrompterView: View {
    @EnvironmentObject var show: ShowController
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var scripts: ScriptLibrary
    /// The full-screen prompter on the prompter screen, which can be see-through (its Dimming
    /// below 100%). The Prompter window (⇧⌘P) is always opaque.
    var onPrompterScreen = false

    var body: some View {
        GeometryReader { geo in
            let seeThrough = onPrompterScreen && show.seeThrough.seeThrough
            // Video is mirrored by its own layer, never inside a scale effect; mirroring and
            // the glass flip cancel each other out.
            let mirrored = show.prompterMirror != show.prompterFlip
            let flip: CGFloat = show.prompterFlip ? -1 : 1
            let h = geo.size.height
            let cornerWidth = geo.size.width * 0.2
            let inset = h * 0.03
            // The prompter follows the mode: slides when presenting, the script otherwise
            // (a deck left open from Present mode doesn't take over a recording).
            let deck = show.mode == .present ? show.presentation : nil
            let script = show.mode != .present && show.prompterShowsScript ? scripts.script : nil
            // The corner holds the self-view with the status, clock and Record button under it.
            let smallSelfView = show.prompterSelfView && (deck != nil || script != nil)
            ZStack {
                if let deck {
                    PresentationPrompterView(presentation: deck, slide: show.slide, textScale: scripts.textSize,
                                             reserveTopRight: (smallSelfView ? cornerWidth * 9 / 16 : 0) + PrompterCorner.controlsHeight(h))
                        .scaleEffect(x: flip, y: 1)
                } else if let script {
                    // The margins stay wider than the corner, so it never covers the text.
                    let margin = max(scripts.textMargin, 0.25)
                    if seeThrough {
                        // Clear behind the text, with the dark edge, and the top faded by a mask.
                        PrompterScriptView(script: script, cursor: scripts.cursor, textScale: scripts.textSize, margin: margin,
                                           transparent: true)
                            .mask(LinearGradient(stops: [.init(color: .black.opacity(0), location: 0),
                                                         .init(color: .black, location: 0.16),
                                                         .init(color: .black, location: 1)],
                                                 startPoint: .top, endPoint: .bottom))
                            .scaleEffect(x: flip, y: 1)
                    } else {
                        PrompterScriptView(script: script, cursor: scripts.cursor, textScale: scripts.textSize, margin: margin)
                            // Fade the top so read text slides away instead of ending in a hard edge.
                            .overlay(alignment: .top) {
                                LinearGradient(colors: [.black, .black.opacity(0)], startPoint: .top, endPoint: .bottom)
                                    .frame(height: h * 0.16)
                                    .allowsHitTesting(false)
                            }
                            .scaleEffect(x: flip, y: 1)
                    }
                } else {
                    ProgramView(display: camera.display, mirrored: mirrored)
                        .overlay {
                            FramingOverlay(guides: camera.framing, signal: camera.signal, mirrored: mirrored,
                                           flipped: show.prompterFlip, showsHint: true)
                        }
                }

                // Halfway down the right side, beside the script (mirrored to the left for glass).
                // With slides open it sits top right, clear of the slide.
                let alignment: Alignment = deck != nil
                    ? (show.prompterFlip ? .topLeading : .topTrailing)
                    : (show.prompterFlip ? .leading : .trailing)
                PrompterCorner(selfView: smallSelfView, mirrored: mirrored, flip: flip, width: cornerWidth, height: h,
                               title: deck?.title ?? (script != nil ? scripts.selected?.title ?? script?.title : nil))
                    // See-through, the corner keeps a dark backing so the self-view and status stay readable.
                    .padding(seeThrough ? h * 0.012 : 0)
                    .background(seeThrough ? Color.black.opacity(0.85) : Color.clear, in: RoundedRectangle(cornerRadius: h * 0.016))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                    .padding(inset)

                PrompterMessages().scaleEffect(x: flip, y: 1)

                if seeThrough, let hint = show.seeThrough.hint {
                    Text(hint)
                        .font(.system(size: max(h * 0.022, 13), weight: .medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, h * 0.015)
                        .padding(.vertical, h * 0.01)
                        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: h * 0.01))
                        .scaleEffect(x: flip, y: 1)
                        .frame(maxWidth: geo.size.width * 0.6)
                        .frame(maxHeight: .infinity, alignment: .top)
                        .padding(.top, h * 0.03)
                        .allowsHitTesting(false)
                }
            }
        }
        // 100% is the opaque black prompter as always; lower lets what's behind show through.
        .background(Color.black.opacity(onPrompterScreen ? show.seeThrough.dimming : 1))
        .onAppear { camera.activate() }
        .onDisappear { camera.deactivate() }
    }
}

/// The prompter's self-view, then REC or READY with the clock, then a Record button that can be
/// clicked right on the prompter screen.
struct PrompterCorner: View {
    @EnvironmentObject var camera: CameraController
    let selfView: Bool
    let mirrored: Bool
    let flip: CGFloat
    let width: CGFloat
    let height: CGFloat

    /// What's being read: the script's title (or the deck's), shown above the self-view.
    let title: String?

    /// One text size and one row height for the status, the clock and the button, so they match.
    private var textSize: CGFloat { height * 0.034 }
    private var rowHeight: CGFloat { height * 0.068 }

    /// Room the title, status, clock and button take, so slides can leave space for them.
    static func controlsHeight(_ h: CGFloat) -> CGFloat { h * 0.3 }

    var body: some View {
        let h = height
        VStack(spacing: h * 0.018) {
            if let title, !title.isEmpty {
                Text(title)
                    .font(.system(size: h * 0.03, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(width: width, alignment: .leading)
                    .scaleEffect(x: flip, y: 1)
            }
            if selfView {
                ProgramView(display: camera.display, mirrored: mirrored)
                    .overlay {
                        FramingOverlay(guides: camera.framing, signal: camera.signal, mirrored: mirrored,
                                       flipped: flip < 0, showsHint: true)
                    }
                    .frame(width: width, height: width * 9 / 16)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.25)))
            }
            VStack(spacing: h * 0.014) {
                // The status gets the whole width, so the full recording time always fits.
                status(height: h)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(context.date.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: textSize, weight: .bold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.75))
                }
                recordButton(height: h)
            }
            .frame(width: width)
            .scaleEffect(x: flip, y: 1)
        }
        .frame(width: width)
    }

    @ViewBuilder
    private func status(height h: CGFloat) -> some View {
        Group {
            if let clock = camera.clock {
                TimelineView(.periodic(from: clock.started, by: 1)) { context in
                    if clock.isPaused {
                        Label("PAUSED \(RecordingClock.format(clock.pausedFor(at: context.date)))", systemImage: "pause.fill")
                    } else {
                        Label("REC \(RecordingClock.format(clock.elapsed(at: context.date)))", systemImage: "circle.fill")
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: rowHeight)
                .background(clock.isPaused ? Color.orange : Color.red, in: RoundedRectangle(cornerRadius: h * 0.014))
            } else if camera.countdown != nil {
                Text("GET READY")
                    .frame(maxWidth: .infinity)
                    .frame(height: rowHeight)
                    .background(Color.orange, in: RoundedRectangle(cornerRadius: h * 0.014))
            } else {
                Text("READY")
                    .frame(maxWidth: .infinity)
                    .frame(height: rowHeight)
                    .background(Color.white.opacity(0.15), in: RoundedRectangle(cornerRadius: h * 0.014))
            }
        }
        .font(.system(size: textSize, weight: .bold).monospacedDigit())
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }

    private func recordButton(height h: CGFloat) -> some View {
        let recording = camera.isRecording
        let counting = camera.countdown != nil
        return Button { camera.toggleRecording() } label: {
            Label(recording ? "Stop" : counting ? "Cancel" : "Record",
                  systemImage: recording ? "stop.fill" : counting ? "xmark" : "record.circle")
                .font(.system(size: textSize, weight: .bold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: rowHeight)
                .background(recording ? Color.white.opacity(0.18) : Color.red, in: RoundedRectangle(cornerRadius: h * 0.014))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(recording ? "Stop recording" : "Start recording (3-2-1 countdown)")
    }
}

/// The countdown in the middle, and a note at the bottom when the prompter isn't hearing the script.
struct PrompterMessages: View {
    @EnvironmentObject var camera: CameraController
    @EnvironmentObject var scripts: ScriptLibrary

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            ZStack {
                if scripts.lost {
                    Text("Not hearing the script. Keep reading, or press ↓ to move ahead.")
                        .font(.system(size: max(h * 0.035, 13), weight: .semibold))
                        .foregroundStyle(.orange)
                        // Readable on a see-through prompter screen too.
                        .shadow(color: .black.opacity(0.8), radius: 2)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                        .padding(.bottom, h * 0.04)
                }
                if let count = camera.countdown {
                    Text("\(count)")
                        .font(.system(size: h * 0.45, weight: .heavy).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.7), radius: h * 0.02)
                }
            }
            .frame(width: geo.size.width, height: h)
            .allowsHitTesting(false)
        }
    }
}
