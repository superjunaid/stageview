import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Settings → Overlays

/// Settings → Overlays: the browser-source pages (VOCA captions, alerts, your own HTML) and
/// where each shows. Its own tab because an overlay can go on the camera, the backdrop or both,
/// and each one has an address, a preview and a few choices that would crowd the Camera tab.
struct WebOverlaySettings: View {
    @ObservedObject var overlays: WebOverlays

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSection("Web overlays") {
                Text("Live captions, graphics and alerts from a browser-source page, drawn over the camera or the backdrop. In VOCA (or any tool with a browser-source overlay), copy the overlay URL and paste it here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("Show web overlays", isOn: $overlays.allOn)
                    .disabled(overlays.overlays.isEmpty)
                    .help("Shows or hides every overlay at once (the Overlays button by Record does the same)")
            }

            ForEach(overlays.overlays) { overlay in
                WebOverlayRow(overlays: overlays, overlay: overlay)
            }

            HStack {
                Button {
                    overlays.add()
                } label: {
                    Label(overlays.overlays.isEmpty ? "Add Overlay" : "Add Another Overlay", systemImage: "plus")
                }
                .disabled(!overlays.canAdd)
                if !overlays.canAdd {
                    Text("Up to \(WebOverlay.maxCount) overlays.").font(.caption).foregroundStyle(.secondary)
                }
            }

            SettingsFooter("Camera overlays are in the preview and the program recording, never in the clean copy or ISO files. Pages are muted and can't be clicked. Turn one on or off from a Stream Deck or a URL call: Settings → Remote → Stream Deck links.")
        }
        .padding(22)
        .frame(width: 440)
    }
}

private struct WebOverlayRow: View {
    @ObservedObject var overlays: WebOverlays
    let overlay: WebOverlay

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            if let enabled = overlays.binding(overlay.id, \.enabled) {
                                Toggle("On", isOn: enabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                                    .help("Loads the page and shows it; off unloads it")
                            }
                            if let name = overlays.binding(overlay.id, \.name) {
                                TextField("Name", text: name)
                                    .help("The name in Stream Deck links: overlay&name=\(overlay.name)")
                            }
                        }
                        WebOverlayStatusLabel(status: overlays.status(of: overlay))
                    }
                    WebOverlayThumbnail(renderer: overlays.renderer(for: overlay))
                }

                HStack {
                    TextField("http://localhost:…/overlay", text: Binding(get: { overlays.draft(for: overlay.id) },
                                                                          set: { overlays.drafts[overlay.id] = $0 }))
                        .onSubmit { overlays.commitDraft(overlay.id) }
                        .help("The browser-source address: http or https (this Mac or the local network is fine), or an HTML file")
                    Button(overlays.drafts[overlay.id] == nil ? "Reload" : "Load") {
                        if overlays.drafts[overlay.id] == nil { overlays.reload(overlay.id) } else { overlays.commitDraft(overlay.id) }
                    }
                    .help("Load the page again from the start")
                    Button("File…") { chooseFile() }
                        .help("Use an HTML file on this Mac")
                }
                if let problem = draftProblem {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                }

                if let target = overlays.binding(overlay.id, \.target) {
                    SettingsRow("Show on") {
                        Picker("Show on", selection: target) {
                            ForEach(WebOverlayTarget.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .help("Camera: the preview and the program recording. Backdrop: the screen behind you.")
                    }
                }
                if let opacity = overlays.binding(overlay.id, \.opacity) {
                    SettingsRow("Opacity") {
                        HStack {
                            Slider(value: Binding(get: { Double(opacity.wrappedValue) }, set: { opacity.wrappedValue = Int($0.rounded()) }),
                                   in: 0...100)
                            Text("\(opacity.wrappedValue)%").monospacedDigit().frame(width: 40, alignment: .trailing)
                        }
                    }
                }
                if overlay.target.onProgram, let order = overlays.binding(overlay.id, \.order),
                   let rate = overlays.binding(overlay.id, \.frameRate) {
                    SettingsRow("On the camera") {
                        HStack {
                            Picker("Order", selection: order) {
                                ForEach(WebOverlayOrder.allCases) { Text($0.label).tag($0) }
                            }
                            .labelsHidden()
                            .help("Captions usually go above the lower third")
                            Picker("Frame rate", selection: rate) {
                                ForEach(WebOverlay.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                            }
                            .labelsHidden()
                            .fixedSize()
                            .help("How often the camera picture takes a new frame of the page")
                        }
                    }
                }
                if let css = overlays.binding(overlay.id, \.css) {
                    DisclosureGroup("Custom CSS") {
                        VStack(alignment: .leading, spacing: 6) {
                            TextEditor(text: css)
                                .font(.system(.caption, design: .monospaced))
                                .frame(height: 60)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.3)))
                            HStack {
                                Text("Added to the page as it loads, like a browser source's custom CSS. Changes reload the page.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Button("Default") { css.wrappedValue = WebOverlay.defaultCSS }
                                    .controlSize(.small)
                            }
                        }
                        .padding(.top, 4)
                    }
                }
                HStack {
                    Spacer()
                    Button("Remove", role: .destructive) { overlays.remove(overlay.id) }
                        .controlSize(.small)
                }
            }
            .padding(6)
        }
    }

    private var draftProblem: String? {
        let text = overlays.draft(for: overlay.id)
        guard !text.isEmpty, case .failure(let problem) = WebOverlayURL.validate(text) else { return nil }
        return problem.message
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.html]
        panel.allowsMultipleSelection = false
        panel.message = "Choose an HTML page with a transparent background"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        overlays.drafts[overlay.id] = url.absoluteString
        overlays.commitDraft(overlay.id)
    }
}

/// Loading, Live or Failed (with why), with a coloured dot.
struct WebOverlayStatusLabel: View {
    let status: WebOverlayStatus

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(status.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private var color: Color {
        switch status {
        case .off: return .secondary.opacity(0.5)
        case .loading: return .yellow
        case .live: return .green
        case .failed: return .red
        }
    }
}

/// The page as it looks now, on a checkerboard so its transparency shows.
private struct WebOverlayThumbnail: View {
    let renderer: WebOverlayRenderer?

    var body: some View {
        Group {
            if let renderer {
                WebOverlayLivePreview(renderer: renderer, fill: false)
            } else {
                Color.clear
            }
        }
        .frame(width: 128, height: 72)
        .background(Checkerboard())
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.3)))
    }
}

/// A renderer's latest picture.
private struct WebOverlayLivePreview: View {
    @ObservedObject var renderer: WebOverlayRenderer
    let fill: Bool

    var body: some View {
        if let image = renderer.preview {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: fill ? .fill : .fit)
        } else {
            Color.clear
        }
    }
}

private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 8
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.35)))
            for row in 0..<Int((size.height / cell).rounded(.up)) {
                for column in 0..<Int((size.width / cell).rounded(.up)) where (row + column) % 2 == 0 {
                    context.fill(Path(CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell)),
                                 with: .color(Color(white: 0.45)))
                }
            }
        }
    }
}

// MARK: - Backdrop

/// The backdrop's web overlays, below or above the lower third. On the backdrop screen the live
/// transparent web views sit over the background; the backdrop monitor shows their snapshots.
struct BackdropWebOverlays: View {
    @ObservedObject var overlays: WebOverlays
    let order: WebOverlayOrder
    let onScreen: Bool
    let blackout: Bool

    var body: some View {
        ZStack {
            ForEach(overlays.backdropRenderers.filter { $0.overlay.order == order }, id: \.overlay.id) { entry in
                if onScreen {
                    WebOverlayHost(renderer: entry.renderer)
                } else {
                    WebOverlayLivePreview(renderer: entry.renderer, fill: true)
                        .opacity(Double(entry.overlay.opacity) / 100)
                }
            }
        }
        .opacity(overlays.allOn && !blackout ? 1 : 0)
        .allowsHitTesting(false)
        .onAppear { if !onScreen { overlays.backdropPreview(true) } }
        .onDisappear { if !onScreen { overlays.backdropPreview(false) } }
    }
}

/// Holds an overlay's live web view in the backdrop window; gives it back when it goes.
private struct WebOverlayHost: NSViewRepresentable {
    let renderer: WebOverlayRenderer

    func makeNSView(context: Context) -> PassThroughView {
        let view = PassThroughView()
        renderer.attach(to: view)
        view.release = { [weak renderer, weak view] in
            if let renderer, let view { renderer.detach(from: view) }
        }
        return view
    }

    func updateNSView(_ view: PassThroughView, context: Context) {
        renderer.attach(to: view)
    }

    static func dismantleNSView(_ view: PassThroughView, coordinator: ()) {
        view.release?()
    }

    final class PassThroughView: NSView {
        var release: (() -> Void)?

        // Clicks go to the backdrop underneath (its right-click menu), never to the page.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: - Live controls

/// OVERLAY on a monitor's header while a web overlay is showing on that picture.
struct WebOverlayBadge: View {
    @ObservedObject var overlays: WebOverlays
    let surface: WebOverlaySurface

    var body: some View {
        if overlays.showing(on: surface) {
            Badge(text: "OVERLAY", color: .purple)
        }
    }
}

/// The Record bar's Overlays button: shows or hides every web overlay. Only there once one is set up.
struct WebOverlaysButton: View {
    @ObservedObject var overlays: WebOverlays

    var body: some View {
        if !overlays.overlays.isEmpty {
            Button { overlays.allOn.toggle() } label: {
                Label("Overlays", systemImage: "captions.bubble")
            }
            .buttonStyle(.bordered)
            .tint(overlays.allOn && overlays.overlays.contains(where: \.enabled) ? .purple : nil)
            .fixedSize()
            .help(overlays.allOn ? "Web overlays are showing. Click to hide them all." : "Web overlays are hidden. Click to show them.")
        }
    }
}

/// The Show menu's web overlay items.
struct WebOverlayMenuItems: View {
    @ObservedObject var overlays: WebOverlays
    let openSettings: () -> Void

    var body: some View {
        Toggle("Show Web Overlays", isOn: $overlays.allOn)
            .disabled(overlays.overlays.isEmpty)
        Button("Web Overlay Settings…", action: openSettings)
    }
}
