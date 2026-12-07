import AppKit
import CoreImage
import ObjectiveC
import SwiftUI
import WebKit

// Each web overlay page runs in its own transparent WKWebView, kept in a borderless window far
// off screen (so it's never seen, clicked or screen-shared). For the camera, the page is
// snapshotted on the main thread at the overlay's frame rate (15, 24 or 30 fps), one snapshot
// at a time; each snapshot is copied into a GPU buffer on a background queue and handed to the
// compositor, which uses whatever frame is newest. The capture queue never waits for a page.
// For the backdrop, the web view itself is moved into the backdrop window, over the background.

/// Which picture a web view draws for.
enum WebOverlaySurface: String {
    case program, backdrop
}

/// One overlay page on one surface. Main thread only.
final class WebOverlayRenderer: NSObject, ObservableObject, WKNavigationDelegate {
    let id: UUID
    let surface: WebOverlaySurface
    @Published private(set) var status = WebOverlayStatus.loading
    /// The latest picture of the page, for Settings and the backdrop monitor.
    @Published private(set) var preview: NSImage?

    let webView: WKWebView
    /// New camera frames (nil when the page has gone), called on a background queue.
    var onFrame: ((CIImage?) -> Void)?
    var onStatus: ((WebOverlayStatus) -> Void)?

    private(set) var overlay: WebOverlay
    private let host: NSWindow
    private let hostContent: NSView
    private weak var attachedContainer: NSView?
    /// The page's layout size in points (CSS pixels): 1920 wide for the camera, like a browser
    /// source in OBS or Ecamm; the screen's size for the backdrop.
    private(set) var layoutSize: CGSize
    /// The width of the snapshots, in pixels.
    private(set) var pixelWidth: CGFloat
    private var timer: Timer?
    private(set) var snapshotRate: Double = 0
    private var inFlight = false
    private var retryAttempt = 0
    private var retry: DispatchWorkItem?
    private var httpError: Int?
    private var lastPreview = 0.0
    private var generation = 0
    /// Milliseconds from asking for a snapshot to having it in a GPU buffer.
    private(set) var snapshotTimes = RollingStats(capacity: 60)

    init(overlay: WebOverlay, surface: WebOverlaySurface, layoutSize: CGSize, pixelWidth: CGFloat) {
        id = overlay.id
        self.surface = surface
        self.overlay = overlay
        self.layoutSize = layoutSize
        self.pixelWidth = pixelWidth

        let configuration = WKWebViewConfiguration()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        // Keep timers and animations running at full speed although the window is never seen.
        configuration.preferences.inactiveSchedulingPolicy = .none
        // Sound never plays (StageView records the microphone); muted video still autoplays.
        configuration.mediaTypesRequiringUserActionForPlayback = .audio
        configuration.userContentController.addUserScript(WKUserScript(source: Self.muteScript, injectionTime: .atDocumentStart,
                                                                       forMainFrameOnly: false))
        if let css = Self.cssScript(overlay.css) {
            configuration.userContentController.addUserScript(css)
        }
        webView = WKWebView(frame: CGRect(origin: .zero, size: layoutSize), configuration: configuration)
        webView.setValue(false, forKey: "drawsBackground")
        webView.underPageBackgroundColor = .clear
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        // A window off screen counts as hidden, and WebKit slows hidden pages to a crawl.
        Self.call(webView, "_setWindowOcclusionDetectionEnabled:", false)
        Self.call(webView, "_setPageMuted:", UInt(1))

        hostContent = NSView(frame: CGRect(origin: .zero, size: layoutSize))
        host = NSWindow(contentRect: CGRect(x: -30_000, y: -30_000, width: layoutSize.width, height: layoutSize.height),
                        styleMask: .borderless, backing: .buffered, defer: false)
        super.init()
        host.isReleasedWhenClosed = false
        host.isOpaque = false
        host.backgroundColor = .clear
        host.hasShadow = false
        host.title = "StageView Web Overlay"
        host.ignoresMouseEvents = true
        host.sharingType = .none
        host.isExcludedFromWindowsMenu = true
        host.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        host.contentView = hostContent
        hostContent.addSubview(webView)
        host.orderFrontRegardless()
        webView.navigationDelegate = self
        webView.alphaValue = surface == .backdrop ? CGFloat(overlay.opacity) / 100 : 1
        load()
    }

    /// Stops everything; the page is unloaded.
    func close() {
        timer?.invalidate()
        timer = nil
        retry?.cancel()
        generation += 1
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.removeFromSuperview()
        host.orderOut(nil)
        host.contentView = nil
        clearFrame()
        onFrame = nil
        onStatus = nil
    }

    // MARK: Settings

    /// New settings: the page reloads only when its address or style sheet changed.
    func update(_ next: WebOverlay) {
        let reloadNeeded = next.url != overlay.url || next.css != overlay.css
        overlay = next
        webView.alphaValue = surface == .backdrop ? CGFloat(next.opacity) / 100 : 1
        if reloadNeeded {
            webView.configuration.userContentController.removeAllUserScripts()
            webView.configuration.userContentController.addUserScript(WKUserScript(source: Self.muteScript,
                                                                                   injectionTime: .atDocumentStart,
                                                                                   forMainFrameOnly: false))
            if let css = Self.cssScript(next.css) { webView.configuration.userContentController.addUserScript(css) }
            reload()
        }
    }

    /// The page's size (and the snapshots' width in pixels).
    func resize(layout: CGSize, pixelWidth: CGFloat) {
        self.pixelWidth = pixelWidth
        guard layout != layoutSize, layout.width > 0, layout.height > 0 else { return }
        layoutSize = layout
        if attachedContainer == nil {
            hostContent.frame = CGRect(origin: .zero, size: layout)
            host.setContentSize(layout)
            webView.frame = CGRect(origin: .zero, size: layout)
        }
    }

    /// Snapshots per second (0 stops them).
    func setSnapshotRate(_ rate: Double) {
        guard rate != snapshotRate else { return }
        snapshotRate = rate
        timer?.invalidate()
        timer = nil
        guard rate > 0 else { return }
        let timer = Timer(timeInterval: 1 / rate, repeats: true) { [weak self] _ in self?.snapshot() }
        timer.tolerance = 0.1 / rate
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Loads the page again from the start (the Reload button).
    func reload() {
        retryAttempt = 0
        load()
    }

    // MARK: Backdrop

    /// Puts the live web view in `container` (the backdrop window), filling it.
    func attach(to container: NSView) {
        guard attachedContainer !== container else { return }
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
        attachedContainer = container
    }

    /// Back off screen, when the backdrop window lets go of it.
    func detach(from container: NSView) {
        guard attachedContainer === container else { return }
        webView.removeFromSuperview()
        webView.autoresizingMask = []
        webView.frame = CGRect(origin: .zero, size: layoutSize)
        hostContent.addSubview(webView)
        attachedContainer = nil
    }

    // MARK: Loading

    private func load() {
        retry?.cancel()
        retry = nil
        httpError = nil
        switch WebOverlayURL.validate(overlay.url) {
        case .failure(let problem):
            webView.stopLoading()
            setStatus(.failed(problem.message))
            clearFrame()
        case .success(let url):
            setStatus(.loading)
            if url.isFileURL {
                webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
            } else {
                webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15))
            }
        }
    }

    /// Takes the page's frame off the camera, after any snapshot still being converted.
    private func clearFrame() {
        guard let onFrame else { return }
        onFrame(nil)
        WebOverlayFrameConverter.shared.afterPendingFrames { onFrame(nil) }
    }

    /// The page didn't load: says why, clears its frame and tries again later.
    private func fail(_ reason: String) {
        clearFrame()
        let delay = WebOverlayRetry.delay(attempt: retryAttempt)
        retryAttempt += 1
        setStatus(.failed("\(reason) Trying again in \(Int(delay)) s."))
        let work = DispatchWorkItem { [weak self] in self?.load() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func setStatus(_ status: WebOverlayStatus) {
        guard status != self.status else { return }
        self.status = status
        onStatus?(status)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if status != .live { setStatus(.loading) }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // The page can load what it likes inside itself, but the overlay itself stays on a web
        // page or a file: no javascript:, mail or app links taking it elsewhere.
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        let mainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let allowed = mainFrame ? ["http", "https", "file", "about"] : ["http", "https", "file", "about", "data", "blob"]
        decisionHandler(allowed.contains(scheme) ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse, http.statusCode >= 400 {
            httpError = http.statusCode
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let code = httpError {
            fail("The server answered \(code) (\(HTTPURLResponse.localizedString(forStatusCode: code)))."
                .replacingOccurrences(of: "..", with: "."))
            return
        }
        retryAttempt = 0
        setStatus(.live)
        snapshot()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    private func failed(_ error: Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        var reason = error.localizedDescription
        if !reason.hasSuffix(".") { reason += "." }
        fail(reason)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fail("The page stopped (its web process quit).")
    }

    // MARK: Snapshots

    /// Takes the next picture of the page, unless one is still on its way.
    func snapshot() {
        guard status == .live, !inFlight, layoutSize.width > 0 else { return }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        // Points: the picture is this many points wide at the window's scale.
        let scale = max(webView.window?.backingScaleFactor ?? 1, 1)
        configuration.snapshotWidth = NSNumber(value: Double(pixelWidth / scale))
        configuration.afterScreenUpdates = false
        inFlight = true
        let started = CACurrentMediaTime()
        let generation = generation
        webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            guard let self, generation == self.generation else { return }
            guard let image, let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                inFlight = false
                return
            }
            let now = CACurrentMediaTime()
            // Settings' thumbnail twice a second; the backdrop monitor every snapshot.
            if surface == .backdrop || now - lastPreview > 0.5 {
                lastPreview = now
                preview = image
            }
            guard surface == .program, let onFrame else {
                inFlight = false
                snapshotTimes.add((now - started) * 1000)
                return
            }
            WebOverlayFrameConverter.shared.convert(cgImage) { [weak self] frame in
                onFrame(frame)
                DispatchQueue.main.async {
                    guard let self, generation == self.generation else { return }
                    self.inFlight = false
                    self.snapshotTimes.add((CACurrentMediaTime() - started) * 1000)
                }
            }
        }
    }

    // MARK: Page scripts

    /// Mutes every audio and video element and Web Audio, whatever the page does.
    static let muteScript = """
    (function () {
      var mute = function (el) { try { el.muted = true; el.volume = 0; } catch (e) {} };
      var play = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () { mute(this); return play.apply(this, arguments); };
      document.addEventListener('play', function (e) { if (e.target instanceof HTMLMediaElement) mute(e.target); }, true);
      if (window.AudioNode && window.AudioDestinationNode) {
        var connect = AudioNode.prototype.connect;
        AudioNode.prototype.connect = function (destination) {
          if (destination instanceof AudioDestinationNode) return destination;
          return connect.apply(this, arguments);
        };
      }
    })();
    """

    /// The overlay's style sheet, added once the page has loaded (like OBS's custom CSS).
    static func cssScript(_ css: String) -> WKUserScript? {
        let trimmed = css.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = try? JSONEncoder().encode(trimmed), let literal = String(data: data, encoding: .utf8)
        else { return nil }
        let source = """
        (function () {
          var style = document.createElement('style');
          style.id = 'stageview-overlay-css';
          style.textContent = \(literal);
          (document.head || document.documentElement).appendChild(style);
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
    }

    /// Calls a WebKit method that isn't public API when it's there; does nothing when it isn't.
    private static func call(_ object: NSObject, _ name: String, _ value: Bool) {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector), let method = class_getInstanceMethod(type(of: object), selector) else { return }
        typealias Function = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(method_getImplementation(method), to: Function.self)(object, selector, value)
    }

    private static func call(_ object: NSObject, _ name: String, _ value: UInt) {
        let selector = NSSelectorFromString(name)
        guard object.responds(to: selector), let method = class_getInstanceMethod(type(of: object), selector) else { return }
        typealias Function = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method_getImplementation(method), to: Function.self)(object, selector, value)
    }
}

/// Copies snapshots into IOSurface-backed buffers on its own queue, so the GPU upload happens
/// here and not on the capture queue.
final class WebOverlayFrameConverter: @unchecked Sendable {
    static let shared = WebOverlayFrameConverter()

    private let queue = DispatchQueue(label: "web-overlay-frames", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private struct Size: Hashable {
        let width: Int
        let height: Int
    }
    private var pools: [Size: CVPixelBufferPool] = [:]

    /// Runs `block` once the snapshots already handed in have been delivered.
    func afterPendingFrames(_ block: @escaping () -> Void) {
        queue.async(execute: block)
    }

    func convert(_ image: CGImage, done: @escaping (CIImage?) -> Void) {
        queue.async { [self] in
            done(makeFrame(image))
        }
    }

    /// The snapshot as a GPU-ready image (premultiplied BGRA, sRGB). Synchronous.
    func makeFrame(_ image: CGImage) -> CIImage? {
        let size = CGSize(width: image.width, height: image.height)
        guard size.width > 0, size.height > 0, let buffer = makeBuffer(size) else { return nil }
        let source = CIImage(cgImage: image)
        context.render(source, to: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: colorSpace])
    }

    private func makeBuffer(_ size: CGSize) -> CVPixelBuffer? {
        let key = Size(width: Int(size.width), height: Int(size.height))
        if pools[key] == nil {
            if pools.count > 4 { pools.removeAll() }
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            pools[key] = pool
        }
        guard let pool = pools[key] else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}

// MARK: - The overlays (main thread)

/// The web overlays the operator set up, their pages, and the all-overlays switch. Main thread only.
final class WebOverlays: ObservableObject {
    struct Key: Hashable {
        let id: UUID
        let surface: WebOverlaySurface
    }

    @Published var overlays: [WebOverlay] {
        didSet {
            guard overlays != oldValue else { return }
            store.save(overlays)
            sync()
        }
    }
    /// Shows or hides every overlay at once (the Record bar's Overlays button, the Show menu,
    /// `overlays&state=`). Each overlay's own switch is in Settings → Overlays.
    @Published var allOn: Bool {
        didSet {
            guard allOn != oldValue else { return }
            store.allOn = allOn
            sync()
        }
    }
    @Published private(set) var renderers: [Key: WebOverlayRenderer] = [:]
    @Published private(set) var statuses: [Key: WebOverlayStatus] = [:]
    /// Address edits not yet loaded (Settings), by overlay.
    @Published var drafts: [UUID: String] = [:]

    private let store: WebOverlayStore
    private var layers: WebOverlayLayers?
    private weak var signal: CameraSignalInfo?
    private var started = false
    private var backdropPreviewers = 0
    private var statsTimer: Timer?
    /// The backdrop screen's size in points.
    var backdropSize = CGSize(width: 1920, height: 1080) {
        didSet { if backdropSize != oldValue { resizeAll() } }
    }

    init(defaults: UserDefaults = .standard) {
        store = WebOverlayStore(defaults: defaults)
        overlays = store.load()
        allOn = store.allOn
    }

    /// The camera compositor's frames and the Signal panel's numbers.
    func attach(layers: WebOverlayLayers, signal: CameraSignalInfo?) {
        self.layers = layers
        self.signal = signal
        sync()
    }

    /// Starts the pages (at launch, once the windows can be made).
    func start() {
        guard !started else { return }
        started = true
        sync()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        statsTimer = timer
    }

    func stop() {
        started = false
        statsTimer?.invalidate()
        statsTimer = nil
        sync()
    }

    // MARK: Editing

    var canAdd: Bool { overlays.count < WebOverlay.maxCount }

    @discardableResult
    func add(name: String = "VOCA", url: String = "") -> WebOverlay? {
        guard canAdd else { return nil }
        let taken = Set(overlays.map { WebOverlayCommand.key($0.name) })
        let overlay = WebOverlay(name: WebOverlayStore.uniqueName(overlays.isEmpty ? name : "Overlay", taken: taken), url: url)
        overlays.append(overlay)
        return overlay
    }

    func remove(_ id: UUID) {
        overlays.removeAll { $0.id == id }
        drafts[id] = nil
    }

    func binding<Value>(_ id: UUID, _ path: WritableKeyPath<WebOverlay, Value>) -> Binding<Value>? {
        guard let current = overlays.first(where: { $0.id == id }) else { return nil }
        return Binding(get: { [weak self] in self?.overlays.first { $0.id == id }?[keyPath: path] ?? current[keyPath: path] },
                       set: { [weak self] value in
                           guard let self, let index = overlays.firstIndex(where: { $0.id == id }) else { return }
                           overlays[index][keyPath: path] = value
                       })
    }

    /// The address as typed in Settings (loaded with Return or Load).
    func draft(for id: UUID) -> String {
        drafts[id] ?? overlays.first { $0.id == id }?.url ?? ""
    }

    func commitDraft(_ id: UUID) {
        guard let draft = drafts[id], let index = overlays.firstIndex(where: { $0.id == id }) else { return }
        drafts[id] = nil
        if overlays[index].url != draft {
            overlays[index].url = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            reload(id)
        }
    }

    func reload(_ id: UUID) {
        for (key, renderer) in renderers where key.id == id { renderer.reload() }
    }

    /// A remote or Stream Deck command; the reason when it can't be done.
    func apply(_ command: WebOverlayCommand) -> String? {
        var list = overlays
        var on = allOn
        let message = WebOverlayCommand.apply(command, to: &list, allOn: &on)
        overlays = list
        allOn = on
        return message
    }

    // MARK: State

    /// The overlay's status: Off when switched off, else its pages' (the worst of them).
    func status(of overlay: WebOverlay) -> WebOverlayStatus {
        guard overlay.enabled else { return .off }
        let mine = [WebOverlaySurface.program, .backdrop].filter { overlay.target.onProgram && $0 == .program || overlay.target.onBackdrop && $0 == .backdrop }
            .compactMap { statuses[Key(id: overlay.id, surface: $0)] }
        if let failed = mine.first(where: { if case .failed = $0 { true } else { false } }) { return failed }
        if mine.contains(.loading) || mine.isEmpty { return started ? .loading : .off }
        return .live
    }

    /// Whether an overlay is showing on that picture now (the monitors' OVERLAY badge).
    func showing(on surface: WebOverlaySurface) -> Bool {
        allOn && overlays.contains { overlay in
            overlay.enabled && (surface == .program ? overlay.target.onProgram : overlay.target.onBackdrop)
                && statuses[Key(id: overlay.id, surface: surface)] == .live
        }
    }

    /// The live web views for the backdrop, in list order (for the backdrop window).
    var backdropRenderers: [(overlay: WebOverlay, renderer: WebOverlayRenderer)] {
        overlays.compactMap { overlay in renderers[Key(id: overlay.id, surface: .backdrop)].map { (overlay, $0) } }
    }

    func renderer(for overlay: WebOverlay) -> WebOverlayRenderer? {
        renderers[Key(id: overlay.id, surface: overlay.target.onProgram ? .program : .backdrop)]
            ?? renderers[Key(id: overlay.id, surface: .backdrop)]
    }

    /// The backdrop monitor shows the backdrop pages more often while it's on screen.
    func backdropPreview(_ appearing: Bool) {
        backdropPreviewers = max(0, backdropPreviewers + (appearing ? 1 : -1))
        updateRates()
    }

    // MARK: Pages

    private var programLayout: (size: CGSize, pixelWidth: CGFloat) {
        let size = layers?.programSize ?? CGSize(width: 1920, height: 1080)
        let aspect = size.width > 0 && size.height > 0 ? size.height / size.width : 9.0 / 16
        // Laid out 1920 wide like a browser source; drawn at the camera's own width (up to 4K).
        return (CGSize(width: 1920, height: (1920 * aspect).rounded()), min(max(size.width, 320), 3840))
    }

    /// Makes, updates and closes pages to match the list.
    private func sync() {
        layers?.configure(overlays)
        layers?.setVisible(allOn)
        var wanted: [Key: WebOverlay] = [:]
        if started {
            for overlay in overlays where overlay.enabled {
                if overlay.target.onProgram { wanted[Key(id: overlay.id, surface: .program)] = overlay }
                if overlay.target.onBackdrop { wanted[Key(id: overlay.id, surface: .backdrop)] = overlay }
            }
        }
        var next = renderers
        for (key, renderer) in renderers where wanted[key] == nil {
            renderer.close()
            next[key] = nil
            statuses[key] = nil
        }
        for (key, overlay) in wanted {
            if let renderer = next[key] {
                renderer.update(overlay)
                continue
            }
            let layout = key.surface == .program ? programLayout : (backdropSize, CGFloat(640))
            let renderer = WebOverlayRenderer(overlay: overlay, surface: key.surface, layoutSize: layout.0, pixelWidth: layout.1)
            renderer.onStatus = { [weak self] status in self?.statuses[key] = status }
            if key.surface == .program, let layers {
                let id = overlay.id
                renderer.onFrame = { [weak layers] image in layers?.setImage(image, for: id) }
            }
            statuses[key] = renderer.status
            next[key] = renderer
        }
        if next.keys != renderers.keys { renderers = next }
        updateRates()
    }

    private func updateRates() {
        for (key, renderer) in renderers {
            guard let overlay = overlays.first(where: { $0.id == key.id }) else { continue }
            switch key.surface {
            case .program:
                // Paused while every overlay is hidden; the page stays loaded.
                renderer.setSnapshotRate(allOn ? Double(overlay.frameRate) : 0)
            case .backdrop:
                // The backdrop shows the web view itself; snapshots are only for the monitor and Settings.
                renderer.setSnapshotRate(backdropPreviewers > 0 ? 10 : 1)
            }
        }
    }

    private func resizeAll() {
        let program = programLayout
        for (key, renderer) in renderers {
            if key.surface == .program {
                renderer.resize(layout: program.size, pixelWidth: program.pixelWidth)
            } else {
                renderer.resize(layout: backdropSize, pixelWidth: 640)
            }
        }
    }

    /// Once a second: follows the camera's picture size and tells the Signal panel how the
    /// pages are being captured.
    private func tick() {
        resizeAll()
        let program = renderers.filter { $0.key.surface == .program && statuses[$0.key] == .live }
        guard allOn, !program.isEmpty else {
            if signal?.overlayCapture != nil { signal?.overlayCapture = nil }
            return
        }
        let rates = Set(program.values.map { Int($0.snapshotRate) }).sorted().map(String.init).joined(separator: "/")
        let times = program.values.compactMap(\.snapshotTimes.average)
        let average = times.isEmpty ? nil : times.reduce(0, +) / Double(times.count)
        let pages = program.count == 1 ? "1 page" : "\(program.count) pages"
        let text = average.map { String(format: "%@ at %@ fps, %.1f ms per snapshot (off the capture queue)", pages, rates, $0) }
            ?? "\(pages) at \(rates) fps"
        if signal?.overlayCapture != text { signal?.overlayCapture = text }
    }
}
