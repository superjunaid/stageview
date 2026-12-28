import Combine
import Foundation
import ImageCaptureCore

/// Canon cameras on USB, and their exposure and white balance. Video still comes in over HDMI;
/// USB is only for control. Off until turned on in Settings → Camera, and it never records,
/// takes a picture, moves focus or touches the card.
final class CanonStudio: NSObject, ObservableObject {
    static let enabledKey = "canonControl"

    @Published private(set) var cameras: [CanonCamera] = []
    /// The controls popover on the camera preview.
    @Published var showingPanel = false
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Self.enabledKey)
            if enabled { search() } else { letGo { [weak self] in self?.searchIfOn() } }
        }
    }

    private let defaults: UserDefaults
    private var browser: ICDeviceBrowser?
    /// Connecting darkens the camera's picture for a few seconds, so never during a recording, here or on the ATEM.
    private var busy = false
    private var watching: AnyCancellable?
    /// Letting go of cameras: nothing connects again until that's done.
    private var leaving = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.enabledKey)
    }

    func start(camera: CameraController) {
        watching = camera.$isRecording.combineLatest(camera.$countdown, camera.atem.$holdsCameras)
            .map { $0 || $1 != nil || $2 }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.recordingChanged($0) }
        busy = camera.isRecording || camera.countdown != nil || camera.atem.holdsCameras
        searchIfOn()
    }

    /// Before quitting: a recording that stops now doesn't connect the cameras waiting for it.
    func stopConnecting() {
        watching = nil
        leaving = true
    }

    /// Lets go of every camera, then calls `done` (within five seconds, even if one hangs).
    func letGo(_ done: @escaping () -> Void) {
        leaving = true
        browser?.stop()
        browser?.delegate = nil
        browser = nil
        let held = cameras
        cameras = []
        showingPanel = false
        var finished = false
        let finish = { [weak self] in
            guard !finished else { return }
            finished = true
            self?.leaving = false
            done()
        }
        let group = DispatchGroup()
        for camera in held {
            group.enter()
            camera.release { group.leave() }
        }
        group.notify(queue: .main, execute: finish)
        if !held.isEmpty { DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: finish) }
    }

    /// "EOS R", or "EOS R (2)" when there's more than one of the same model.
    func title(of camera: CanonCamera) -> String {
        let same = cameras.filter { $0.model.name == camera.model.name }
        guard same.count > 1, let index = same.firstIndex(where: { $0 === camera }) else { return camera.model.name }
        return "\(camera.model.name) (\(index + 1))"
    }

    private func searchIfOn() {
        if enabled { search() }
    }

    private func search() {
        guard browser == nil, !leaving else { return }
        let browser = ICDeviceBrowser()
        browser.delegate = self
        if let mask = ICDeviceTypeMask(rawValue: ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue) {
            browser.browsedDeviceTypeMask = mask
        }
        self.browser = browser
        browser.start()
    }

    private func recordingChanged(_ recording: Bool) {
        busy = recording
        if !recording { cameras.filter { $0.phase == .waiting }.forEach { $0.connect() } }
    }
}

extension CanonStudio: ICDeviceBrowserDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard browser === self.browser, let found = device as? ICCameraDevice, found.usbVendorID == CanonModel.vendor,
              !cameras.contains(where: { $0.device === found }) else { return }
        let camera = CanonCamera(device: found, model: CanonModel(product: Int(found.usbProductID), reportedName: found.name))
        cameras.append(camera)
        // Untested models wait for Connect.
        guard camera.model.tested else { return }
        if busy { camera.wait() } else { camera.connect() }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        cameras.first { $0.device === device }?.unplugged()
        cameras.removeAll { $0.device === device }
    }
}

/// One Canon: connecting, its settings as it reports them, and changing them.
final class CanonCamera: NSObject, ObservableObject, Identifiable {
    enum Phase: Equatable {
        case untested, waiting, connecting, ready, failed(String)
    }

    let device: ICCameraDevice
    let model: CanonModel
    @Published private(set) var phase = Phase.untested
    @Published private(set) var state = CanonState()
    /// The setting being changed, until the camera confirms it.
    @Published private(set) var changing: CanonSetting?
    /// Why the last change didn't take.
    @Published private(set) var problem: String?

    private let queue = DispatchQueue(label: "com.podglue.stageview.canon")
    private var session: CanonSession?
    private var polling: Timer?
    private var pollPending = false
    private var misses = 0
    /// Counts connection attempts, so a late answer to an old one is ignored.
    private var attempt = 0

    init(device: ICCameraDevice, model: CanonModel) {
        self.device = device
        self.model = model
        super.init()
        device.delegate = self
    }

    func wait() { phase = .waiting }

    func connect() {
        guard phase != .connecting, phase != .ready else { return }
        phase = .connecting
        problem = nil
        attempt += 1
        let current = attempt
        if device.hasOpenSession { takeControl() } else { device.requestOpenSession() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.attempt == current, self.phase == .connecting else { return }
            self.fail("The camera didn't answer.")
        }
    }

    func change(_ setting: CanonSetting, to value: UInt32) {
        guard phase == .ready, changing == nil, let session, state.value(setting) != value else { return }
        changing = setting
        problem = nil
        queue.async { [weak self] in
            let result = Result { try session.change(setting, to: value) }
            let state = session.state
            DispatchQueue.main.async {
                guard let self else { return }
                self.changing = nil
                self.show(state)
                if case .failure(let error) = result { self.problem = Self.text(error) }
            }
        }
    }

    func release(_ done: @escaping () -> Void) {
        attempt += 1
        polling?.invalidate()
        polling = nil
        // Connected but not yet in control leaves the picture dark, so that's put right too.
        let session = session ?? (device.hasOpenSession ? CanonSession(transport: CanonUSB(device: device), remoteMode: model.remoteMode) : nil)
        self.session = nil
        // `self` is kept until the camera has been let go.
        queue.async { [self] in
            session?.release()
            DispatchQueue.main.async { [self] in
                if device.hasOpenSession { device.requestCloseSession() }
                // The session closes on its own time; the app may quit right after `done`.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: done)
            }
        }
    }

    func unplugged() {
        attempt += 1
        polling?.invalidate()
        polling = nil
        session = nil
    }

    /// First thing once connected: the picture is dark until this is done.
    private func takeControl() {
        guard session == nil else { return }
        let session = CanonSession(transport: CanonUSB(device: device), remoteMode: model.remoteMode)
        self.session = session
        let current = attempt
        queue.async { [weak self] in
            let result = Result { try session.takeControl() }
            let state = session.state
            DispatchQueue.main.async {
                guard let self, self.attempt == current else { return }
                switch result {
                case .success:
                    self.show(state)
                    self.phase = .ready
                    self.misses = 0
                    self.startPolling()
                case .failure(let error):
                    self.fail(Self.text(error))
                }
            }
        }
    }

    /// Follows the camera's own dials, and notices when it stops answering.
    private func startPolling() {
        polling?.invalidate()
        polling = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
    }

    private func poll() {
        guard !pollPending, changing == nil, let session else { return }
        pollPending = true
        queue.async { [weak self] in
            let result = Result { try session.refresh() }
            let state = session.state
            DispatchQueue.main.async {
                guard let self else { return }
                self.pollPending = false
                guard self.session === session else { return }
                switch result {
                case .success:
                    self.misses = 0
                    self.show(state)
                case .failure(let error):
                    self.misses += 1
                    if self.misses >= 3 { self.fail(Self.text(error)) }
                }
            }
        }
    }

    private func show(_ new: CanonState) {
        if new != state { state = new }
    }

    private func fail(_ text: String) {
        attempt += 1
        polling?.invalidate()
        polling = nil
        session = nil
        phase = .failed(text)
    }

    private static func text(_ error: Error) -> String {
        (error as? CanonProblem)?.text ?? error.localizedDescription
    }
}

extension CanonCamera: ICCameraDeviceDelegate {
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        guard phase == .connecting else { return }
        if error != nil {
            fail("The camera didn't open. Another app may be using it.")
        } else {
            takeControl()
        }
    }

    func didRemove(_ device: ICDevice) {}
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}

/// Commands over USB. ImageCaptureCore is spoken to on the main thread, while the camera's
/// queue waits here for the answer.
final class CanonUSB: CanonTransport {
    private let device: ICCameraDevice

    init(device: ICCameraDevice) { self.device = device }

    /// Written on ImageCaptureCore's thread, read after the wait.
    private final class Answer {
        var data = Data(), response = Data()
        var error: Error?
    }

    func send(_ code: UInt16, _ parameters: [UInt32], data: Data?) throws -> Data {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let done = DispatchSemaphore(value: 0)
        let answer = Answer()
        DispatchQueue.main.async { [device] in
            device.requestSendPTPCommand(CanonPTP.command(code, parameters), outData: data) { first, second, error in
                answer.data = first
                answer.response = second
                answer.error = error
                done.signal()
            }
        }
        guard done.wait(timeout: .now() + 10) == .success else { throw CanonProblem("The camera stopped answering.") }
        if let error = answer.error { throw CanonProblem("The camera couldn't be reached: \(error.localizedDescription)") }
        return try Self.payload(answer.data, answer.response)
    }

    /// Apple's header names the two values loosely, so the answer is told from the data by its shape.
    static func payload(_ first: Data, _ second: Data) throws -> Data {
        let swapped = CanonPTP.responseCode(second) == nil && CanonPTP.responseCode(first) != nil
        let (content, response) = swapped ? (second, first) : (first, second)
        guard let code = CanonPTP.responseCode(response) else { throw CanonProblem("The camera's answer couldn't be read.") }
        guard code == CanonPTP.ok else { throw CanonProblem(String(format: "The camera refused (0x%04X).", Int(code))) }
        return CanonPTP.payload(content)
    }
}
