import AppKit
import CoreImage
import QuartzCore
import XCTest
@testable import StageView

// StageView 0.18: web overlays (VOCA's captions and graphics, any browser source) on the camera
// picture and the backdrop.

// MARK: - Saved list and migration

final class WebOverlayStoreTests: XCTestCase {
    func testRoundTripAndTheAllOverlaysSwitch() {
        let defaults = TestDefaults.fresh("webOverlays.roundTrip")
        let store = WebOverlayStore(defaults: defaults)
        XCTAssertEqual(store.load(), [])
        XCTAssertTrue(store.allOn, "on unless switched off")
        let voca = WebOverlay(name: "VOCA", url: "http://localhost:8080/overlay", target: .both, opacity: 80,
                              css: "body{background:transparent}", order: .belowLowerThird, frameRate: 24)
        store.save([voca])
        XCTAssertEqual(store.load(), [voca])
        store.allOn = false
        XCTAssertFalse(WebOverlayStore(defaults: defaults).allOn)
        // Saved under the keys StoredKeysTests lists.
        XCTAssertNotNil(defaults.data(forKey: "webOverlays"))
        XCTAssertNotNil(defaults.object(forKey: "webOverlaysOn"))
    }

    func testNewOverlayDefaults() {
        let overlay = WebOverlay(name: "VOCA", url: "")
        XCTAssertTrue(overlay.enabled)
        XCTAssertEqual(overlay.target, .program)
        XCTAssertEqual(overlay.opacity, 100)
        XCTAssertEqual(overlay.order, .aboveLowerThird, "captions sit on top of the lower third")
        XCTAssertEqual(overlay.frameRate, 30)
        XCTAssertTrue(overlay.css.contains("background-color: rgba(0, 0, 0, 0)"))
    }

    func testMigrationFromPartialUnknownAndOddSaves() throws {
        func load(_ json: String) -> [WebOverlay] {
            let defaults = TestDefaults.fresh("webOverlays.migration")
            defaults.set(Data(json.utf8), forKey: WebOverlayStore.key)
            return WebOverlayStore(defaults: defaults).load()
        }
        // Only a name and an address: everything else is the default.
        let minimal = load(#"{"version": 1, "overlays": [{"name": "VOCA", "url": "http://localhost:3000"}]}"#)
        XCTAssertEqual(minimal.count, 1)
        XCTAssertEqual(minimal[0].name, "VOCA")
        XCTAssertTrue(minimal[0].enabled)
        XCTAssertEqual(minimal[0].target, .program)
        XCTAssertEqual(minimal[0].css, WebOverlay.defaultCSS)
        // A newer version's values: unknown target and order fall back, numbers are kept in range.
        let future = load(#"{"version": 7, "overlays": [{"name": "A", "url": "x", "target": "hologram", "order": "sideways", "opacity": 150, "frameRate": 60, "glow": true}, {"name": "B", "url": "y", "target": "camera", "opacity": -5, "frameRate": 20}, {"name": "C", "url": "z", "opacity": 55.6}]}"#)
        XCTAssertEqual(future.map(\.target), [.program, .program, .program])
        XCTAssertEqual(future[0].order, .aboveLowerThird)
        XCTAssertEqual(future.map(\.opacity), [100, 0, 56])
        XCTAssertEqual(future.map(\.frameRate), [30, 24, 30])
        // A bare list (no version) is read too.
        XCTAssertEqual(load(#"[{"name": "Alerts", "url": "https://streamlabs.com/alert-box/v3/abc", "target": "backdrop"}]"#).first?.target, .backdrop)
        // At most four; names made unique so name= picks one.
        let many = load(#"{"overlays": [{"name": "VOCA"}, {"name": "voca"}, {"name": "Alerts"}, {"name": " "}, {"name": "Fifth"}]}"#)
        XCTAssertEqual(many.map(\.name), ["VOCA", "voca 2", "Alerts", "Overlay"])
        XCTAssertEqual(Set(many.map(\.id)).count, 4)
        // Anything unreadable: nothing, not a crash.
        XCTAssertEqual(load("not json"), [])
    }

    func testControllerAddsUpToFourAndNamesThem() {
        let overlays = WebOverlays(defaults: TestDefaults.fresh("webOverlays.controller"))
        XCTAssertEqual(overlays.add()?.name, "VOCA")
        XCTAssertEqual(overlays.add()?.name, "Overlay")
        XCTAssertEqual(overlays.add()?.name, "Overlay 2")
        XCTAssertNotNil(overlays.add())
        XCTAssertFalse(overlays.canAdd)
        XCTAssertNil(overlays.add())
        // Not started (as in tests and before launch finishes): no pages are loaded.
        XCTAssertTrue(overlays.renderers.isEmpty)
        XCTAssertEqual(overlays.status(of: overlays.overlays[0]), .off)
        overlays.remove(overlays.overlays[0].id)
        XCTAssertEqual(overlays.overlays.count, 3)
        // Saved as they change.
        XCTAssertEqual(WebOverlayStore(defaults: TestDefaults.fresh("webOverlays.controller.reload")).load(), [])
    }

    func testDraftAddressesLoadOnlyWhenCommitted() {
        let defaults = TestDefaults.fresh("webOverlays.drafts")
        let overlays = WebOverlays(defaults: defaults)
        let id = overlays.add()!.id
        overlays.drafts[id] = " http://localhost:8080/overlay "
        XCTAssertEqual(overlays.overlays[0].url, "", "typing doesn't reload the page on every key")
        overlays.commitDraft(id)
        XCTAssertEqual(overlays.overlays[0].url, "http://localhost:8080/overlay")
        XCTAssertNil(overlays.drafts[id])
        XCTAssertEqual(WebOverlayStore(defaults: defaults).load().first?.url, "http://localhost:8080/overlay")
    }
}

// MARK: - Addresses

final class WebOverlayURLTests: XCTestCase {
    private func url(_ text: String) -> URL? { try? WebOverlayURL.validate(text).get() }
    private func problem(_ text: String) -> WebOverlayURL.Problem? {
        if case .failure(let problem) = WebOverlayURL.validate(text) { return problem }
        return nil
    }

    func testWebPagesAndLocalAddresses() {
        XCTAssertEqual(url("https://streamlabs.com/alert-box/v3/abc")?.absoluteString, "https://streamlabs.com/alert-box/v3/abc")
        XCTAssertEqual(url("http://localhost:8080/overlay")?.host, "localhost")
        XCTAssertEqual(url("HTTP://127.0.0.1:9000/captions?speaker=1")?.port, 9000)
        // As pasted without a scheme: http.
        XCTAssertEqual(url("localhost:8080/overlay")?.absoluteString, "http://localhost:8080/overlay")
        XCTAssertEqual(url("192.168.1.20:4000")?.absoluteString, "http://192.168.1.20:4000")
        XCTAssertEqual(url("  studio-mac.local:3000/voca  ")?.absoluteString, "http://studio-mac.local:3000/voca")
    }

    func testOtherSchemesAreRefused() {
        XCTAssertEqual(problem("javascript:alert(1)"), .unsupportedScheme("javascript"))
        XCTAssertEqual(problem("data:text/html,<b>hi</b>"), .unsupportedScheme("data"))
        XCTAssertEqual(problem("ftp://example.com/overlay.html"), .unsupportedScheme("ftp"))
        XCTAssertEqual(problem("about:blank"), .unsupportedScheme("about"))
        XCTAssertEqual(problem("vnc://studio.local"), .unsupportedScheme("vnc"))
        XCTAssertEqual(problem(""), .empty)
        XCTAssertEqual(problem("   "), .empty)
        XCTAssertEqual(problem("http://"), .missingHost)
    }

    func testFilesThatExist() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("overlay-\(UUID().uuidString).html")
        try "<html></html>".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertEqual(url(file.absoluteString), file)
        XCTAssertEqual(problem(file.deletingLastPathComponent().appendingPathComponent("missing.html").absoluteString), .fileNotFound)
    }

    func testLocalAddresses() {
        for local in ["http://localhost:8080", "http://127.0.0.1:1", "http://10.0.0.5", "http://192.168.1.20:4000",
                      "http://172.20.1.1", "http://studio-mac.local", "http://voca:3000", "http://[::1]:8080"] {
            XCTAssertTrue(WebOverlayURL.isLocal(URL(string: local)!), local)
        }
        for remote in ["https://streamlabs.com", "http://172.32.0.1", "http://8.8.8.8"] {
            XCTAssertFalse(WebOverlayURL.isLocal(URL(string: remote)!), remote)
        }
    }

    func testRetryBacksOff() {
        XCTAssertEqual((0..<8).map(WebOverlayRetry.delay(attempt:)), [1, 2, 4, 8, 16, 30, 30, 30])
    }

    func testAppTransportSecurityAllowsOnlyLocalNetworking() throws {
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("App/Info.plist")
        let info = try XCTUnwrap(NSDictionary(contentsOf: plist))
        let ats = try XCTUnwrap(info["NSAppTransportSecurity"] as? [String: Any])
        XCTAssertEqual(ats["NSAllowsLocalNetworking"] as? Bool, true)
        XCTAssertNil(ats["NSAllowsArbitraryLoads"], "no general ATS exception")
        XCTAssertNil(ats["NSAllowsArbitraryLoadsInWebContent"])
    }
}

// MARK: - Compositing

final class WebOverlayCompositingTests: XCTestCase {
    /// A red box at x 250-350, rows 280-320 from the top (where the test lower third's white bar
    /// is), transparent elsewhere (Core Image, bottom-left origin).
    private func redBox(width: CGFloat = 640, height: CGFloat = 360) -> CIImage {
        let scale = width / 640
        let box = CIImage(color: CIColor(red: 1, green: 0, blue: 0))
            .cropped(to: CGRect(x: 250 * scale, y: 40 * scale, width: 100 * scale, height: 40 * scale))
        return box.composited(over: CIImage(color: .clear)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private func compositor(graphics: Bool = false, overlay: WebOverlay? = nil, image: CIImage? = nil) -> ProgramCompositor {
        let compositor = ProgramCompositor()
        if graphics { compositor.setGraphics(TestFrames.lowerThird()) }
        if let overlay {
            compositor.webOverlays.configure([overlay])
            compositor.webOverlays.setImage(image ?? redBox(), for: overlay.id)
        }
        return compositor
    }

    private func close(_ a: (Int, Int, Int), _ b: (Int, Int, Int), _ tolerance: Int = 2) -> Bool {
        max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2)) <= tolerance
    }

    func testAboveOrBelowTheLowerThird() {
        let camera = TestFrames.chart()
        let above = compositor(graphics: true, overlay: WebOverlay(name: "VOCA", url: "x", order: .aboveLowerThird))
        let below = compositor(graphics: true, overlay: WebOverlay(name: "VOCA", url: "x", order: .belowLowerThird))
        let onTop = above.renderFrame(camera, frameDuration: 1).program
        let underneath = below.renderFrame(camera, frameDuration: 1).program
        XCTAssertTrue(close(TestFrames.pixel(onTop, 300, 300), (255, 0, 0)), "captions over the lower third: \(TestFrames.pixel(onTop, 300, 300))")
        XCTAssertTrue(close(TestFrames.pixel(underneath, 300, 300), (255, 255, 255)), "the lower third covers it")
        // The lower third where the overlay is transparent, and the camera above both: unchanged.
        for frame in [onTop, underneath] {
            XCTAssertTrue(close(TestFrames.pixel(frame, 150, 310), (255, 255, 255)))
            XCTAssertTrue(close(TestFrames.pixel(frame, 400, 60), TestFrames.pixel(camera, 400, 60)))
        }
    }

    func testOverlayAloneLeavesTheRestOfThePictureAlone() {
        let camera = TestFrames.chart()
        let frame = compositor(overlay: WebOverlay(name: "VOCA", url: "x")).renderFrame(camera, frameDuration: 1)
        XCTAssertFalse(frame.program === camera, "an overlay is rendered even with no look, background or graphics")
        XCTAssertTrue(frame.overlaysActive)
        XCTAssertTrue(close(TestFrames.pixel(frame.program, 300, 300), (255, 0, 0)))
        for (x, y) in [(10, 10), (330, 10), (630, 150), (20, 250), (200, 300), (600, 350)] {
            XCTAssertTrue(close(TestFrames.pixel(frame.program, x, y), TestFrames.pixel(camera, x, y), 1), "at \(x),\(y)")
        }
    }

    func testOpacity() {
        let grey = TestFrames.buffer(width: 640, height: 360) { _, _ in (128, 128, 128) }
        let half = compositor(overlay: WebOverlay(name: "VOCA", url: "x", opacity: 50)).renderFrame(grey, frameDuration: 1).program
        let p = TestFrames.pixel(half, 300, 300)
        XCTAssertGreaterThan(p.0, 150)
        XCTAssertLessThan(p.0, 240)
        XCTAssertLessThan(p.1, 110)
        XCTAssertGreaterThan(p.1, 40)
        // 0% is nothing at all: the camera buffer passes straight through.
        let none = compositor(overlay: WebOverlay(name: "VOCA", url: "x", opacity: 0)).renderFrame(grey, frameDuration: 1)
        XCTAssertTrue(none.program === grey)
    }

    func testNeverInTheCleanCopyOrISO() {
        let camera = TestFrames.chart()
        for graphics in [false, true] {
            let frame = compositor(graphics: graphics, overlay: WebOverlay(name: "VOCA", url: "x")).renderFrame(camera, frameDuration: 1)
            XCTAssertTrue(frame.clean === camera)
            XCTAssertFalse(frame.program === camera)
            XCTAssertTrue(Recorder.videoFrame(for: .clean, program: frame.program, clean: frame.clean) === camera)
            XCTAssertTrue(Recorder.videoFrame(for: .isoCamera, program: frame.program, clean: frame.clean) === camera)
            XCTAssertTrue(Recorder.videoFrame(for: .program, program: frame.program, clean: frame.clean) === frame.program)
            XCTAssertTrue(close(TestFrames.pixel(frame.program, 300, 300), (255, 0, 0)))
            XCTAssertTrue(TestFrames.pixel(frame.clean, 300, 300) == TestFrames.pixel(camera, 300, 300))
        }
    }

    func testOnlyCameraOverlaysAndOnlyWhileShown() {
        let camera = TestFrames.chart()
        // A backdrop-only overlay never reaches the camera picture.
        let backdrop = WebOverlay(name: "Alerts", url: "x", target: .backdrop)
        XCTAssertTrue(compositor(overlay: backdrop).renderFrame(camera, frameDuration: 1).program === camera)
        // Switched off, or every overlay hidden: the camera passes straight through.
        XCTAssertTrue(compositor(overlay: WebOverlay(name: "VOCA", url: "x", enabled: false)).renderFrame(camera, frameDuration: 1).program === camera)
        let hidden = compositor(overlay: WebOverlay(name: "VOCA", url: "x"))
        hidden.webOverlays.setVisible(false)
        XCTAssertTrue(hidden.renderFrame(camera, frameDuration: 1).program === camera)
        hidden.webOverlays.setVisible(true)
        XCTAssertFalse(hidden.renderFrame(camera, frameDuration: 1).program === camera)
        // Both: on the camera too.
        XCTAssertFalse(compositor(overlay: WebOverlay(name: "VOCA", url: "x", target: .both)).renderFrame(camera, frameDuration: 1).program === camera)
    }

    /// The capture queue only ever takes the newest frame there is: a page that hasn't sent one
    /// yet changes nothing, and frames arriving mid-render never hold it up.
    func testUsesTheLatestFrameWithoutWaiting() {
        let camera = TestFrames.chart()
        let overlay = WebOverlay(name: "VOCA", url: "x")
        let c = ProgramCompositor()
        c.webOverlays.configure([overlay])
        // Loading, no frame yet: the camera as it is.
        XCTAssertTrue(c.renderFrame(camera, frameDuration: 1).program === camera)
        let red = redBox()
        let blue = CIImage(color: CIColor(red: 0, green: 0, blue: 1)).cropped(to: CGRect(x: 250, y: 40, width: 100, height: 40))
            .composited(over: CIImage(color: .clear)).cropped(to: CGRect(x: 0, y: 0, width: 640, height: 360))
        c.webOverlays.setImage(red, for: overlay.id)
        XCTAssertTrue(close(TestFrames.pixel(c.renderFrame(camera, frameDuration: 1).program, 300, 300), (255, 0, 0)))
        // Another queue hands in frames as fast as it can while the camera renders.
        let stop = DispatchSemaphore(value: 0)
        let writer = DispatchQueue(label: "snapshots")
        var running = true
        let lock = NSLock()
        writer.async {
            var flip = false
            while lock.withLock({ running }) {
                c.webOverlays.setImage(flip ? red : blue, for: overlay.id)
                flip.toggle()
            }
            stop.signal()
        }
        var worst = 0.0
        for _ in 0..<60 {
            let started = CACurrentMediaTime()
            let frame = c.renderFrame(camera, frameDuration: 1.0 / 30).program
            worst = max(worst, CACurrentMediaTime() - started)
            let p = TestFrames.pixel(frame, 300, 300)
            XCTAssertTrue(close(p, (255, 0, 0)) || close(p, (0, 0, 255)), "a whole frame, red or blue: \(p)")
        }
        lock.withLock { running = false }
        stop.wait()
        XCTAssertLessThan(worst, 0.1, "no frame waited on the page")
    }

    func testOverlayCostIsSampled() {
        let camera = TestFrames.chart()
        let c = compositor(overlay: WebOverlay(name: "VOCA", url: "x"))
        let costs = (0..<(ProgramCompositor.costSampleInterval * 2)).compactMap { _ in c.renderFrame(camera, frameDuration: 1.0 / 30).overlayCost }
        XCTAssertEqual(costs.count, 2, "measured about once a second at 30 fps")
        XCTAssertTrue(costs.allSatisfy { $0 >= 0 })
        // No overlay, nothing to measure.
        let none = ProgramCompositor()
        XCTAssertTrue((0..<60).allSatisfy { _ in none.renderFrame(camera, frameDuration: 1.0 / 30).overlayCost == nil })
    }

    /// What a 1080p web overlay adds to the program per frame, for the PR and the < 3 ms target.
    func testOverlayCostAt1080p() throws {
        let camera = TestFrames.buffer(width: 1920, height: 1080) { x, y in
            (UInt8((x * 255) / 1920), UInt8((y * 255) / 1080), UInt8(((x + y) * 255) / 3000))
        }
        // A snapshot as the converter makes it: an IOSurface buffer, sRGB.
        let page = redBox(width: 1920, height: 1080)
        let context = CIContext()
        let cg = context.createCGImage(page, from: page.extent)!
        let frame = WebOverlayFrameConverter.shared.makeFrame(cg)!
        func average(_ c: ProgramCompositor, _ frames: Int = 60) -> Double {
            for _ in 0..<10 { _ = c.renderFrame(camera, frameDuration: 1.0 / 30) }
            let started = CACurrentMediaTime()
            for _ in 0..<frames { _ = c.renderFrame(camera, frameDuration: 1.0 / 30) }
            return (CACurrentMediaTime() - started) / Double(frames) * 1000
        }
        let overlay = WebOverlay(name: "VOCA", url: "x")
        let graphicsOnly = average(compositor(graphics: true))
        let both = average(compositor(graphics: true, overlay: overlay, image: frame))
        let alone = average(compositor(overlay: overlay, image: frame))
        let convertStarted = CACurrentMediaTime()
        for _ in 0..<10 { _ = WebOverlayFrameConverter.shared.makeFrame(cg) }
        let convert = (CACurrentMediaTime() - convertStarted) / 10 * 1000
        print(String(format: "WEB OVERLAY COST 1080p: graphics only %.2f ms, graphics+overlay %.2f ms (adds %.2f); overlay alone "
                     + "(camera otherwise passed through) %.2f ms; snapshot to GPU buffer %.2f ms (off the capture queue)",
                     graphicsOnly, both, both - graphicsOnly, alone, convert))
        // Timing limits hold on real Macs; CI runners have a slow virtual GPU, so there the costs are only printed.
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil, "timing limits are checked on real Macs, not CI")
        XCTAssertLessThan(both - graphicsOnly, 3)
        XCTAssertLessThan(alone, 3)
    }
}

// MARK: - A real page

final class WebOverlaySnapshotTests: XCTestCase {
    /// Loads a local HTML page (transparent, with a red box) into a web view, takes its frames as
    /// the app does, and checks the program: red at the box, the camera untouched elsewhere.
    func testLocalPageReachesTheProgram() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("overlay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("overlay.html")
        try """
        <!doctype html><html><head><style>html, body { margin: 0; background: transparent; }</style></head>
        <body><div style="position:absolute; left:100px; top:100px; width:200px; height:100px; background:#ff0000"></div></body></html>
        """.write(to: file, atomically: true, encoding: .utf8)

        let overlay = WebOverlay(name: "Test", url: file.absoluteString)
        let compositor = ProgramCompositor()
        compositor.webOverlays.configure([overlay])
        let renderer = WebOverlayRenderer(overlay: overlay, surface: .program, layoutSize: CGSize(width: 640, height: 360),
                                          pixelWidth: 640)
        defer { renderer.close() }
        renderer.onFrame = { [weak layers = compositor.webOverlays] image in layers?.setImage(image, for: overlay.id) }
        renderer.setSnapshotRate(30)
        let deadline = Date().addingTimeInterval(20)
        while compositor.webOverlays.current().isEmpty, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        guard !compositor.webOverlays.current().isEmpty else {
            throw XCTSkip("The web view didn't produce a frame here (status: \(renderer.status.text)); WebKit may not run headless.")
        }
        XCTAssertEqual(renderer.status, .live)
        XCTAssertNotNil(renderer.preview, "Settings gets a thumbnail")

        let camera = TestFrames.chart()
        let frame = compositor.renderFrame(camera, frameDuration: 1)
        XCTAssertTrue(frame.clean === camera)
        let box = TestFrames.pixel(frame.program, 200, 150)
        XCTAssertTrue(box.0 > 240 && box.1 < 15 && box.2 < 15, "red at the box: \(box)")
        for (x, y) in [(50, 50), (500, 300), (620, 20), (90, 150), (310, 150), (200, 90), (200, 210)] {
            let a = TestFrames.pixel(frame.program, x, y), b = TestFrames.pixel(camera, x, y)
            XCTAssertLessThanOrEqual(max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2)), 1, "unchanged at \(x),\(y): \(a) vs \(b)")
        }
    }

    /// The whole path the app uses: Settings' list, started pages, the camera's frames, the
    /// badge's state and the all-overlays switch.
    func testControllerDrivesTheCamera() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("overlay-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("captions.html")
        try "<html><body style='margin:0;background:transparent'><p style='color:#fff;background:#00f'>Hello</p></body></html>"
            .write(to: file, atomically: true, encoding: .utf8)

        let compositor = ProgramCompositor()
        let overlays = WebOverlays(defaults: TestDefaults.fresh("webOverlays.endToEnd"))
        overlays.attach(layers: compositor.webOverlays, signal: nil)
        let overlay = try XCTUnwrap(overlays.add(url: file.absoluteString))
        overlays.start()
        defer { overlays.stop() }
        XCTAssertEqual(overlays.renderers.count, 1)
        let deadline = Date().addingTimeInterval(20)
        while compositor.webOverlays.current().isEmpty, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        guard !compositor.webOverlays.current().isEmpty else {
            throw XCTSkip("The web view didn't produce a frame here; WebKit may not run headless.")
        }
        XCTAssertEqual(overlays.status(of: overlays.overlays[0]), .live)
        XCTAssertTrue(overlays.showing(on: .program))
        XCTAssertFalse(overlays.showing(on: .backdrop))
        XCTAssertEqual(overlays.renderers.values.first?.snapshotRate, 30)

        // Hidden: nothing on the camera, snapshots paused, the page still loaded.
        overlays.allOn = false
        XCTAssertTrue(compositor.webOverlays.current().isEmpty)
        XCTAssertFalse(overlays.showing(on: .program))
        XCTAssertEqual(overlays.renderers.values.first?.snapshotRate, 0)
        XCTAssertEqual(overlays.renderers.count, 1)
        overlays.allOn = true
        XCTAssertFalse(compositor.webOverlays.current().isEmpty)

        // On the backdrop as well: a second page for the backdrop.
        overlays.binding(overlay.id, \.target)?.wrappedValue = .both
        XCTAssertEqual(overlays.renderers.count, 2)
        XCTAssertEqual(overlays.backdropRenderers.count, 1)
        // Switched off: unloaded and off the camera.
        overlays.binding(overlay.id, \.enabled)?.wrappedValue = false
        XCTAssertTrue(overlays.renderers.isEmpty)
        XCTAssertTrue(compositor.webOverlays.current().isEmpty)
        XCTAssertEqual(overlays.status(of: overlays.overlays[0]), .off)
    }

    func testAPageThatCantLoadSaysWhyAndRetries() throws {
        _ = NSApplication.shared
        // Nothing listens on port 9 (discard) on a Mac: the connection is refused.
        let renderer = WebOverlayRenderer(overlay: WebOverlay(name: "Gone", url: "http://127.0.0.1:9/overlay"), surface: .program,
                                          layoutSize: CGSize(width: 640, height: 360), pixelWidth: 640)
        defer { renderer.close() }
        let deadline = Date().addingTimeInterval(15)
        while renderer.status == .loading, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        guard case .failed(let reason) = renderer.status else {
            throw XCTSkip("No failure reported here (status: \(renderer.status.text)).")
        }
        XCTAssertTrue(reason.contains("Trying again in 1 s"), reason)

        let invalid = WebOverlayRenderer(overlay: WebOverlay(name: "Bad", url: "javascript:alert(1)"), surface: .program,
                                         layoutSize: CGSize(width: 640, height: 360), pixelWidth: 640)
        defer { invalid.close() }
        XCTAssertEqual(invalid.status, .failed(WebOverlayURL.Problem.unsupportedScheme("javascript").message))
    }
}

// MARK: - Remote and Stream Deck

final class WebOverlayRemoteTests: XCTestCase {
    func testParsing() {
        XCTAssertEqual(WebOverlayCommand.parse(action: "overlay", name: "VOCA", state: "on"), .one(name: "VOCA", .on))
        XCTAssertEqual(WebOverlayCommand.parse(action: "overlay", name: "VOCA", state: "OFF"), .one(name: "VOCA", .off))
        XCTAssertEqual(WebOverlayCommand.parse(action: "overlay", name: "VOCA", state: nil), .one(name: "VOCA", .toggle))
        XCTAssertEqual(WebOverlayCommand.parse(action: "overlay", name: "VOCA", state: "sideways"), .one(name: "VOCA", .toggle))
        XCTAssertEqual(WebOverlayCommand.parse(action: "overlays", name: nil, state: "off"), .all(.off))
        XCTAssertEqual(WebOverlayCommand.parse(action: "overlays", name: nil, state: nil), .all(.toggle))
        // overlay without a name is still the lower third (title, subtitle, visible...).
        XCTAssertNil(WebOverlayCommand.parse(action: "overlay", name: nil, state: nil))
        XCTAssertNil(WebOverlayCommand.parse(action: "overlay", name: "  ", state: "on"))
        XCTAssertNil(WebOverlayCommand.parse(action: "text", name: "VOCA", state: "on"))
        XCTAssertNil(WebOverlayCommand.parse(action: "live", name: "VOCA", state: nil))
        XCTAssertTrue(RemoteServer.actions.isSuperset(of: ["overlay", "overlays"]))
    }

    func testApplying() {
        var list = [WebOverlay(name: "VOCA Captions", url: "x"), WebOverlay(name: "Alerts", url: "y", enabled: false)]
        var on = true
        XCTAssertNil(WebOverlayCommand.apply(.one(name: "voca-captions", .off), to: &list, allOn: &on), "names match loosely")
        XCTAssertFalse(list[0].enabled)
        XCTAssertNil(WebOverlayCommand.apply(.one(name: "VOCA CAPTIONS", .toggle), to: &list, allOn: &on))
        XCTAssertTrue(list[0].enabled)
        // Hidden with the all-overlays switch: turning one on brings it (and the switch) back.
        XCTAssertNil(WebOverlayCommand.apply(.all(.off), to: &list, allOn: &on))
        XCTAssertFalse(on)
        XCTAssertNil(WebOverlayCommand.apply(.one(name: "Alerts", .toggle), to: &list, allOn: &on))
        XCTAssertTrue(on)
        XCTAssertTrue(list[1].enabled)
        XCTAssertNil(WebOverlayCommand.apply(.all(.toggle), to: &list, allOn: &on))
        XCTAssertFalse(on)
        XCTAssertNotNil(WebOverlayCommand.apply(.one(name: "Nope", .on), to: &list, allOn: &on))
        XCTAssertEqual(WebOverlayCommand.apply(.one(name: "Nope", .on), to: &list, allOn: &on), "There's no web overlay called Nope.")
    }

    func testControllerAppliesAndSaves() {
        let defaults = TestDefaults.fresh("webOverlays.remote")
        let overlays = WebOverlays(defaults: defaults)
        overlays.add()
        XCTAssertNil(overlays.apply(.all(.off)))
        XCTAssertFalse(WebOverlayStore(defaults: defaults).allOn)
        XCTAssertNil(overlays.apply(.one(name: "voca", .on)))
        XCTAssertTrue(overlays.allOn)
        XCTAssertNil(overlays.apply(.one(name: "voca", .off)))
        XCTAssertEqual(WebOverlayStore(defaults: defaults).load().first?.enabled, false)
    }

    func testStreamDeckLinks() {
        // Without overlays: the fixed list, which includes the all-overlays links.
        XCTAssertEqual(StreamDeckCatalog.groups(overlayNames: []).count, StreamDeckCatalog.groups.count)
        let actions = StreamDeckCatalog.groups.flatMap(\.links).map(\.action)
        XCTAssertTrue(actions.contains("overlays&state=toggle"))
        XCTAssertTrue(actions.contains("overlays&state=on"))
        XCTAssertTrue(actions.contains("overlays&state=off"))
        // With overlays: on, off and on/off for each, by name.
        let groups = StreamDeckCatalog.groups(overlayNames: ["VOCA", "Alerts & Co"])
        let each = groups.last!.links
        XCTAssertEqual(each.map(\.action), [
            "overlay&name=VOCA&state=toggle", "overlay&name=VOCA&state=on", "overlay&name=VOCA&state=off",
            "overlay&name=Alerts%20%26%20Co&state=toggle", "overlay&name=Alerts%20%26%20Co&state=on",
            "overlay&name=Alerts%20%26%20Co&state=off",
        ])
        for link in groups.flatMap(\.links) {
            XCTAssertTrue(RemoteServer.actions.contains(String(link.action.split(separator: "&").first!)), link.action)
        }
        // The query string reads back as the name, as the remote's request parser sees it.
        let url = URLComponents(string: StreamDeckCatalog.url(each[3].action, token: "abc"))!
        XCTAssertEqual(url.queryItems?.first { $0.name == "name" }?.value, "Alerts & Co")
        XCTAssertEqual(url.queryItems?.first { $0.name == "state" }?.value, "toggle")
    }

    func testPhonePageButtonUsesAKnownAction() {
        XCTAssertTrue(RemotePage.html.contains("data-a=\"overlays\""))
    }
}

// MARK: - Settings and live controls

final class WebOverlaySettingsTests: XCTestCase {
    func testOverlaysTab() {
        XCTAssertEqual(ShowController.SettingsTab(argument: "overlays"), .overlays)
        XCTAssertEqual(ShowController.SettingsTab(argument: "overlay"), .overlays)
        XCTAssertEqual(SettingsRoute.overlays.tab, .overlays)
        let show = ShowController()
        show.route(.overlays)
        XCTAssertEqual(show.settingsTab, .overlays)
    }

    func testTargets() {
        XCTAssertEqual(WebOverlayTarget.program.label, "Camera", "the same word as the lower third's Show on")
        XCTAssertTrue(WebOverlayTarget.both.onProgram && WebOverlayTarget.both.onBackdrop)
        XCTAssertFalse(WebOverlayTarget.backdrop.onProgram)
        XCTAssertFalse(WebOverlayTarget.program.onBackdrop)
        XCTAssertEqual(WebOverlayTarget(name: "camera"), .program)
    }

    func testStatusWords() {
        XCTAssertEqual(WebOverlayStatus.loading.text, "Loading")
        XCTAssertEqual(WebOverlayStatus.live.text, "Live")
        XCTAssertEqual(WebOverlayStatus.failed("Couldn't connect.").text, "Failed: Couldn't connect.")
    }

    /// The Record bar stays within six live controls: Lower Third, Overlays, Prompter, Pause,
    /// Record and the device line. Elsewhere the switch is in the Show menu.
    func testOverlaysButtonIsOnlyInTheRecordBar() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/StageView")
        let control = try String(contentsOf: sources.appendingPathComponent("ControlView.swift"), encoding: .utf8)
        XCTAssertEqual(control.components(separatedBy: "WebOverlaysButton(").count - 1, 1)
        let app = try String(contentsOf: sources.appendingPathComponent("StageViewApp.swift"), encoding: .utf8)
        XCTAssertTrue(app.contains("WebOverlayMenuItems("))
    }
}
