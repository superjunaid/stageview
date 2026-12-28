import AVFoundation
import SwiftUI

/// The camera side of the studio: captures the camera and microphone, turns camera frames into
/// the program feed (camera + on-camera graphics), and records it to ~/Movies/StageView with an
/// optional clean copy and an on-device transcript.
///
/// For development without a camera, set STAGEVIEW_TEST_CAMERA to a video file path; it plays
/// in a loop in place of the camera and microphone.
final class CameraController: ObservableObject {
    enum TranscriptStatus: Equatable {
        case working
        case done(URL)
        case failed(String)
    }

    @Published private(set) var devices: [AVCaptureDevice] = []
    @Published var selectedID: String? {
        didSet {
            UserDefaults.standard.set(selectedID, forKey: "cameraID")
            pictureLook.select(cameraID: lookCameraID)
            configure()
        }
    }
    @Published private(set) var microphones: [AVCaptureDevice] = []
    @Published var microphoneID: String? {
        didSet {
            UserDefaults.standard.set(microphoneID, forKey: "microphoneID")
            configure()
        }
    }
    @Published private(set) var message: String?

    @Published private(set) var isRecording = false
    @Published private(set) var recordingStarted: Date?
    /// The recording's running time, without the time spent paused.
    @Published private(set) var clock: RecordingClock?
    /// Pause Recording: the camera and previews keep running, nothing is written until Resume.
    @Published private(set) var isPaused = false
    @Published private(set) var countdown: Int?
    @Published private(set) var lastRecording: URL?
    /// The recording that just finished, shown with Open / Show in Finder until dismissed.
    @Published var savedRecording: (url: URL, duration: TimeInterval)?
    @Published private(set) var transcript: TranscriptStatus?
    /// The last take, which Continue This Take can add to (until StageView quits).
    @Published private(set) var continuable: ContinuableTake?
    /// The new part of a continued take is being joined onto it.
    @Published private(set) var joining = false
    /// Why Continue This Take didn't happen, or what happened to the parts, in plain words.
    @Published var takeNote: String?
    /// Microphone level, 0–1, while the camera is running.
    @Published private(set) var audioLevel: Double = 0

    @Published var useCountdown = CameraController.setting("useCountdown", default: true) {
        didSet { UserDefaults.standard.set(useCountdown, forKey: "useCountdown") }
    }
    @Published var saveCleanCopy = CameraController.setting("saveCleanCopy", default: false) {
        didSet { UserDefaults.standard.set(saveCleanCopy, forKey: "saveCleanCopy") }
    }
    @Published var transcribe = CameraController.setting("transcribe", default: true) {
        didSet { UserDefaults.standard.set(transcribe, forKey: "transcribe") }
    }
    @Published var saveAudioFile = CameraController.setting("saveAudioFile", default: false) {
        didSet { UserDefaults.standard.set(saveAudioFile, forKey: "saveAudioFile") }
    }
    /// ISO tracks: the camera alone (no graphics, no sound) and the microphone alone (every input
    /// channel, untouched, uncompressed WAV), as separate files that line up with the recording.
    @Published var recordISO = CameraController.setting("recordISO", default: false) {
        didSet { UserDefaults.standard.set(recordISO, forKey: "recordISO") }
    }
    /// How strongly the green screen keys: 0.2 (only the screen's exact colour) to 0.6.
    @Published var keyStrength = UserDefaults.standard.object(forKey: "keyStrength") as? Double ?? 0.35 {
        didSet {
            UserDefaults.standard.set(keyStrength, forKey: "keyStrength")
            compositor.backgroundReplacer.strength = Float(keyStrength)
        }
    }
    /// Green screen: puts the live background behind the person, filling the whole frame.
    @Published var replaceBackground = CameraController.setting("replaceBackground", default: false) {
        didSet {
            UserDefaults.standard.set(replaceBackground, forKey: "replaceBackground")
            compositor.backgroundReplacer.enabled = replaceBackground
        compositor.backgroundReplacer.strength = Float(keyStrength)
        }
    }

    /// The frame rate StageView picks camera formats for (Settings → Recording → Signal).
    @Published var frameRateTarget = CameraFormatStore().target {
        didSet {
            formatStore.target = frameRateTarget
            formatSettingsChanged()
        }
    }

    /// What the camera offers, what was chosen, what arrives and what's recorded.
    let signal = CameraSignalInfo()
    /// Grid, center lines and the centering hint on the camera previews (never in the program).
    let framing = FramingGuides()
    private let formatStore = CameraFormatStore()
    /// The software look (Picture Quality) for the current camera, saved per camera.
    /// Exposure and white balance on a Canon connected by USB.
    let canon = CanonStudio()
    /// The ATEM switcher the cameras go into, when there is one.
    let atem = AtemSwitcher()
    private(set) lazy var pictureLook = PictureLook(processor: compositor.look, cameraID: lookCameraID)
    /// Whose look applies: the camera's uniqueID, or none (the global look) for the test video.
    private var lookCameraID: String? { testSourceURL == nil ? selectedID : nil }

    var selectedName: String {
        if testSource != nil { return "Test video" }
        return devices.first { $0.uniqueID == selectedID }?.localizedName ?? "No camera"
    }

    /// The camera's name in pickers, marked when it's an HDMI capture device.
    static func label(for device: AVCaptureDevice) -> String {
        CameraSignalInfo.isCaptureCard(device) ? "\(device.localizedName) (HDMI capture)" : device.localizedName
    }

    var microphoneName: String {
        if testSource != nil { return "Test video audio" }
        return microphones.first { $0.uniqueID == microphoneID }?.localizedName ?? "No microphone"
    }

    /// Lets the script prompter roll with the recording and name the file. True when the
    /// recording continues the last take.
    var onRecordingStarted: ((Bool) -> Void)?
    /// The saved file and its length, or nil when the recording failed. A new take: a continued
    /// one reports through `onTakeContinued` instead (or here, as a take of its own, if its
    /// parts couldn't be joined).
    var onRecordingFinished: ((URL?, TimeInterval) -> Void)?
    /// Pause Recording (true) and Resume (false).
    var onRecordingPaused: ((Bool) -> Void)?
    /// A continued take's recording stopped; its parts are being joined.
    var onContinueStopped: (() -> Void)?
    /// The take's file, now joined with the new part, and its whole length.
    var onTakeContinued: ((URL, TimeInterval) -> Void)?
    /// A reason the take can't be continued right now (it's being sent to PodGlue, say).
    var continueBlocker: ((URL) -> String?)?
    var recordingName: (() -> String?)?
    /// Named during the countdown, used when it ends.
    private var pendingFiles: TakeJoin.Files?

    /// A take Continue This Take can add a part to.
    struct ContinuableTake: Equatable {
        let files: TakeJoin.Files
        let format: TakeJoin.Format
        let duration: TimeInterval
        /// How many parts it's made of so far.
        let parts: Int
    }

    /// Whether the recording now running continues the last take.
    var isContinuing: Bool { continuing != nil }
    private var continuing: ContinuableTake?
    /// The take a countdown will continue.
    private var pendingContinue: ContinuableTake?

    let compositor = ProgramCompositor()
    let display = ProgramDisplay()
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "capture", qos: .userInteractive)
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()
    private lazy var handler = CaptureHandler(
        video: { [weak self] in self?.handleVideo($0) },
        audio: { [weak self] in self?.handleAudio($0) },
        dropped: { [weak self] in self?.signal.probe.dropped($0, now: CACurrentMediaTime()) })
    private var observers: [NSObjectProtocol] = []
    private var countdownTimer: Timer?
    /// Views showing the program, plus an active recording; the camera runs only while one exists.
    private var viewers = 0
    private var active: Bool { viewers > 0 }
    private let testSourceURL = ProcessInfo.processInfo.environment["STAGEVIEW_TEST_CAMERA"].map(URL.init(fileURLWithPath:))
    private var testSource: TestSource?

    private let tapLock = NSLock()
    private var audioTap: ((CMSampleBuffer) -> Void)?
    /// What the camera and microphone are sending now, for checking a take can be continued.
    private let liveLock = NSLock()
    private var liveSize: CGSize?
    private var liveAudio: TakeJoin.AudioSpec?
    private var liveRawAudio: TakeJoin.AudioSpec?

    // Capture-queue state.
    private var recorder: Recorder?
    private var audioFormat: CMAudioFormatDescription?
    /// The microphone's own format, before the voice is put on both channels (for the ISO audio).
    private var rawAudioFormat: CMAudioFormatDescription?
    private var lastFrameTime = CMTime.invalid
    private var levelSamples = 0

    init() {
        compositor.backgroundReplacer.enabled = replaceBackground
        selectedID = UserDefaults.standard.string(forKey: "cameraID")
        microphoneID = UserDefaults.standard.string(forKey: "microphoneID")
        pictureLook.onChange = { [weak self] look in self?.signal.setLook(look) }
        signal.setLook(pictureLook.look)
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        videoOutput.setSampleBufferDelegate(handler, queue: queue)
        // Float PCM at the device's own channel count; handleAudio turns it into the voice on
        // both sides (see voice(from:)).
        audioOutput.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 48_000,
        ]
        audioOutput.setSampleBufferDelegate(handler, queue: queue)

        let center = NotificationCenter.default
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshDevices()
            })
        }
    }

    private static func setting(_ key: String, default value: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? value
    }

    /// Called when a program view appears; the camera stays off while none is showing.
    func activate() {
        viewers += 1
        if viewers == 1 {
            signal.startPolling()
            start()
        }
    }

    func deactivate() {
        viewers = max(viewers - 1, 0)
        guard viewers == 0 else { return }
        audioLevel = 0
        signal.stopPolling()
        testSource?.stop()
        testSource = nil
        queue.async { [session, display] in
            session.stopRunning()
            display.clear()
        }
    }

    // MARK: Recording

    /// Record button: starts the countdown (or recording), stops a recording, or cancels a countdown.
    func toggleRecording() {
        if countdown != nil {
            countdownTimer?.invalidate()
            countdown = nil
            pendingContinue = nil
            pendingFiles = nil
            atem.recordingEnded()
        } else if isRecording {
            stopRecording()
        } else {
            begin(continuing: nil)
        }
    }

    /// Starts a recording after the countdown (when it's on).
    private func begin(continuing take: ContinuableTake?) {
        pendingContinue = take
        guard useCountdown else {
            prepareFiles()
            return startRecording()
        }
        countdown = 3
        countdownTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self, let count = countdown else { return timer.invalidate() }
            if count > 1 {
                countdown = count - 1
                // The ATEM gets the last second of the countdown to start in.
                if count == 2 { prepareFiles() }
            } else {
                timer.invalidate()
                countdown = nil
                startRecording()
            }
        }
    }

    /// Names the files about to be recorded, and starts the ATEM on the same name.
    private func prepareFiles() {
        let files = nextFiles(continuing: pendingContinue)
        pendingFiles = files
        atem.recordingBegan(name: files.program.deletingPathExtension().lastPathComponent)
    }

    private func nextFiles(continuing take: ContinuableTake?) -> TakeJoin.Files {
        if let take {
            // The same files as the take, as its next part, next to it.
            var number = take.parts + 1
            while take.files.part(number).all.contains(where: { FileManager.default.fileExists(atPath: $0.url.path) }) {
                number += 1
            }
            return take.files.part(number)
        } else {
            let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("StageView", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let title = recordingName?() ?? "StageView"
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
            let name = atem.together ? AtemRecording.fileName(title, at: .now) : "\(title) \(formatter.string(from: .now))"
            return TakeJoin.Files(
                program: folder.appendingPathComponent("\(name).mov"),
                clean: saveCleanCopy ? folder.appendingPathComponent("\(name) (clean).mov") : nil,
                isoCamera: recordISO ? folder.appendingPathComponent("\(name) ISO Camera.mov") : nil,
                isoAudio: recordISO ? folder.appendingPathComponent("\(name) ISO Audio.wav") : nil)
        }
    }

    private func startRecording() {
        guard !isRecording else { return }
        let take = pendingContinue
        pendingContinue = nil
        let files = pendingFiles ?? nextFiles(continuing: take)
        pendingFiles = nil

        activate()  // Keeps the camera running even if no program view is on screen.
        savedRecording = nil
        transcript = nil
        message = nil
        takeNote = nil
        continuing = take
        isRecording = true
        isPaused = false
        recordingStarted = .now
        clock = RecordingClock(started: .now)
        let frameRate = signal.active?.fps
        queue.async { [self] in
            recorder = Recorder(files: files, frameRate: frameRate)
        }
        onRecordingStarted?(take != nil)
    }

    /// Pause Recording / Resume Recording. Stopping while paused saves the recording as usual.
    func togglePause() {
        setPaused(!isPaused)
    }

    /// Pause (`state=on`), resume (`off`) or flip (`toggle`) from the remote or a Stream Deck key.
    func pauseRequest(_ request: PauseRequest) {
        if let paused = request.target(isRecording: isRecording, isPaused: isPaused) { setPaused(paused) }
    }

    private func setPaused(_ paused: Bool) {
        guard isRecording, paused != isPaused else { return }
        isPaused = paused
        if paused { clock?.pause(at: .now) } else { clock?.resume(at: .now) }
        queue.async { [self] in
            if paused { recorder?.pause() } else { recorder?.resume() }
        }
        onRecordingPaused?(paused)
    }

    /// Stops recording; `completion` runs once the files are fully written (and a continued
    /// take's parts joined, so quitting never leaves a join half done).
    func stopRecording(then completion: (() -> Void)? = nil) {
        guard isRecording else {
            completion?()
            return
        }
        atem.recordingEnded()
        queue.async { [self] in
            guard let recorder else { return }
            self.recorder = nil
            let files = recorder.files, format = recorder.format
            recorder.finish { [weak self] succeeded in
                guard let self else {
                    completion?()
                    return
                }
                finishedRecording(files, format: format, succeeded: succeeded, then: completion)
            }
        }
    }

    // MARK: Continue This Take

    /// Records a new part and joins it onto the end of the last take, as one take.
    func continueLastTake() {
        guard !isRecording, countdown == nil, !joining, let take = continuable else { return }
        takeNote = nil
        if let reason = continueRefusal(take) {
            takeNote = reason
            // Shown in the Recording saved bar, so bring it back if it was dismissed.
            if savedRecording == nil { savedRecording = (take.files.program, take.duration) }
            return
        }
        begin(continuing: take)
    }

    /// Why `take` can't be continued now, or nil.
    func continueRefusal(_ take: ContinuableTake) -> String? {
        if let missing = take.files.all.first(where: { !FileManager.default.fileExists(atPath: $0.url.path) }) {
            return "\(missing.url.lastPathComponent) isn't there any more, so this take can't be continued."
        }
        if let reason = continueBlocker?(take.files.program) { return reason }
        // What the camera sends now; anything not known yet is checked again when the parts join.
        let (size, audio, raw) = liveLock.withLock { (liveSize, liveAudio, liveRawAudio) }
        let now = TakeJoin.Format(size: size ?? take.format.size, frameRate: signal.active?.fps,
                                  audio: audio ?? take.format.audio,
                                  isoAudio: take.format.isoAudio == nil ? nil : raw ?? take.format.isoAudio)
        return TakeJoin.mismatch(take: take.format, now: now)
    }

    func revealLastRecording() {
        if let lastRecording { NSWorkspace.shared.activateFileViewerSelecting([lastRecording]) }
    }

    func openLastRecording() {
        if let lastRecording { NSWorkspace.shared.open(lastRecording) }
    }

    private func finishedRecording(_ files: TakeJoin.Files, format: TakeJoin.Format?, succeeded: Bool,
                                   then completion: (() -> Void)?) {
        let duration = clock?.elapsed(at: .now) ?? recordingStarted.map { Date.now.timeIntervalSince($0) } ?? 0
        isRecording = false
        isPaused = false
        recordingStarted = nil
        clock = nil
        // A format change asked for during the recording happens now.
        if signal.pendingChoice != nil { configure() }
        deactivate()
        if let take = continuing {
            continuing = nil
            onContinueStopped?()
            finishedPart(files, format: format, duration: duration, succeeded: succeeded, of: take, then: completion)
            return
        }
        defer { completion?() }
        onRecordingFinished?(succeeded ? files.program : nil, duration)
        guard succeeded else {
            message = "Recording failed. Check that the camera is connected."
            return
        }
        saved(files, format: format, duration: duration, parts: 1)
    }

    /// A take is on disk: show it, offer Continue This Take, and transcribe it.
    private func saved(_ files: TakeJoin.Files, format: TakeJoin.Format?, duration: TimeInterval, parts: Int) {
        lastRecording = files.program
        savedRecording = (files.program, duration)
        continuable = format.map { ContinuableTake(files: files, format: $0, duration: duration, parts: parts) }
        process(files.program)
    }

    /// The new part of a continued take is written: join it on, or keep it as a take of its own.
    private func finishedPart(_ part: TakeJoin.Files, format: TakeJoin.Format?, duration: TimeInterval,
                              succeeded: Bool, of take: ContinuableTake, then completion: (() -> Void)?) {
        guard succeeded, let format else {
            defer { completion?() }
            message = "Recording failed. Check that the camera is connected."
            lastRecording = take.files.program
            savedRecording = (take.files.program, take.duration)
            return
        }
        let total = take.duration + duration
        lastRecording = take.files.program
        savedRecording = (take.files.program, total)
        switch TakeJoin.plan(take: take.files, takeFormat: take.format, part: part, partFormat: format) {
        case .failure(let refusal):
            keepSeparate(part, format: format, duration: duration, reason: refusal.localizedDescription)
            completion?()
        case .success(let jobs):
            joining = true
            Task { @MainActor [weak self] in
                defer { completion?() }
                do {
                    try await TakeJoin.join(jobs)
                    try TakeJoin.commit(jobs)
                    guard let self else { return }
                    joining = false
                    onTakeContinued?(take.files.program, total)
                    saved(take.files, format: take.format, duration: total, parts: take.parts + 1)
                } catch {
                    NSLog("StageView: couldn't join %@ onto %@: %@", part.program.lastPathComponent,
                          take.files.program.lastPathComponent, "\(error)")
                    self?.joining = false
                    self?.keepSeparate(part, format: format, duration: duration, reason: error.localizedDescription)
                }
            }
        }
    }

    /// The parts couldn't be joined: the new part becomes a take of its own. Nothing is deleted.
    private func keepSeparate(_ part: TakeJoin.Files, format: TakeJoin.Format, duration: TimeInterval, reason: String) {
        onRecordingFinished?(part.program, duration)
        saved(part, format: format, duration: duration, parts: 1)
        takeNote = "Couldn't join the new part onto the take (\(reason)). Both parts are kept as separate takes."
    }

    private var transcription: Task<Void, Never>?

    /// The transcript and the separate audio file, when asked for.
    private func process(_ url: URL) {
        guard transcribe || saveAudioFile else {
            transcript = nil
            return
        }
        transcript = transcribe ? .working : nil
        let keepAudio = saveAudioFile, wantsTranscript = transcribe
        // One at a time: a continued take's transcript is written after the first part's.
        let previous = transcription
        transcription = Task { @MainActor [weak self] in
            await previous?.value
            do {
                let result = try await Transcription.process(movie: url, keepAudio: keepAudio, transcribe: wantsTranscript)
                guard self?.lastRecording == url else { return }
                if let text = result { self?.transcript = .done(text) }
            } catch {
                guard self?.lastRecording == url else { return }
                self?.transcript = wantsTranscript ? .failed(error.localizedDescription) : nil
            }
        }
    }

    // MARK: Frames (capture queue)

    private func handleVideo(_ sample: CMSampleBuffer) {
        guard let camera = CMSampleBufferGetImageBuffer(sample) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        let duration = lastFrameTime.isValid ? (time - lastFrameTime).seconds : 1.0 / 30
        lastFrameTime = time
        let started = CACurrentMediaTime()
        let frame = compositor.renderFrame(camera, frameDuration: min(max(duration, 0.001), 0.1))
        let processing = CACurrentMediaTime() - started - frame.comparisonTime
        // The operator's "before" (if held) goes to their preview only; the recording always
        // gets the program, and the clean and ISO files the untouched camera buffer.
        display.show(frame.program, preview: frame.preview, at: time)
        let size = CGSize(width: CVPixelBufferGetWidth(frame.program), height: CVPixelBufferGetHeight(frame.program))
        liveLock.withLock { liveSize = size }
        recorder?.appendVideo(program: frame.program, clean: frame.clean, at: time, audioFormat: audioFormat,
                              rawAudioFormat: rawAudioFormat)
        framing.detector.consider(camera, now: started)
        let probe = signal.probe
        probe.frame(at: time.seconds, size: CGSize(width: CVPixelBufferGetWidth(camera), height: CVPixelBufferGetHeight(camera)),
                    processingTime: processing, now: started)
        probe.look(active: frame.lookActive, cost: frame.lookCost)
        probe.overlays(active: frame.overlaysActive, cost: frame.overlayCost)
        probe.recorder(sizes: recorder?.sizes, skipped: recorder?.skippedFrames ?? 0,
                       failures: recorder?.failedAppends ?? 0, now: started)
    }

    /// Hands microphone audio to another listener (the prompter's voice following).
    func setAudioTap(_ tap: ((CMSampleBuffer) -> Void)?) {
        tapLock.withLock { audioTap = tap }
    }

    private func handleAudio(_ input: CMSampleBuffer) {
        rawAudioFormat = CMSampleBufferGetFormatDescription(input)
        recorder?.appendRawAudio(input)
        guard let sample = voice(from: input) else { return }
        audioFormat = CMSampleBufferGetFormatDescription(sample)
        let (spec, raw) = (TakeJoin.AudioSpec(audioFormat), TakeJoin.AudioSpec(rawAudioFormat))
        liveLock.withLock {
            liveAudio = spec
            liveRawAudio = raw
        }
        recorder?.appendAudio(sample)
        tapLock.withLock { audioTap }?(sample)
        levelSamples += 1
        guard levelSamples % 3 == 0 else { return }
        let level = Self.level(of: sample)
        DispatchQueue.main.async { self.audioLevel = level }
    }

    /// Smoothed loudness of each input channel, to tell which one the voice is on.
    private var channelEnergy: [Double] = []
    private var stereoFormat: CMAudioFormatDescription?

    /// Audio interfaces put a mic on one channel of a stereo pair: a Scarlett Solo's mic input
    /// is the left channel and its guitar input the right. Averaging the two would halve the
    /// voice, and recording them as they are plays it from the left speaker only. So take the
    /// channel(s) the voice is on and put it on both sides, at full level.
    private func voice(from sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              format.mFormatID == kAudioFormatLinearPCM, format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0, format.mBitsPerChannel == 32
        else { return sample }
        let channels = Int(format.mChannelsPerFrame)
        let frames = CMSampleBufferGetNumSamples(sample)
        var blockBuffer: CMBlockBuffer?
        var list = AudioBufferList()
        guard channels > 0, frames > 0,
              CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sample, bufferListSizeNeededOut: nil, bufferListOut: &list,
                bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: nil,
                blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &blockBuffer) == noErr,
              let data = list.mBuffers.mData else { return nil }
        let input = data.assumingMemoryBound(to: Float.self)

        if channelEnergy.count != channels { channelEnergy = Array(repeating: 0, count: channels) }
        for channel in 0..<channels {
            var sum: Float = 0
            for frame in 0..<frames {
                let value = input[frame * channels + channel]
                sum += value * value
            }
            // About two seconds of memory, so a pause doesn't flip channels.
            channelEnergy[channel] = channelEnergy[channel] * 0.97 + Double(sum / Float(frames)) * 0.03
        }
        let loudest = channelEnergy.indices.max { channelEnergy[$0] < channelEnergy[$1] } ?? 0
        // Channels within 3 dB of the loudest carry the voice too (a stereo mic): mix those.
        let active = channelEnergy.indices.filter { channelEnergy[$0] >= channelEnergy[loudest] * 0.5 }

        var output = [Float](repeating: 0, count: frames * 2)
        let scale = 1 / Float(active.count)
        for frame in 0..<frames {
            var value: Float = 0
            for channel in active { value += input[frame * channels + channel] }
            value *= scale
            output[2 * frame] = value
            output[2 * frame + 1] = value
        }
        return stereoBuffer(output, frames: frames, sampleRate: format.mSampleRate,
                            time: CMSampleBufferGetPresentationTimeStamp(sample))
    }

    private func stereoBuffer(_ samples: [Float], frames: Int, sampleRate: Double, time: CMTime) -> CMSampleBuffer? {
        if stereoFormat == nil || CMAudioFormatDescriptionGetStreamBasicDescription(stereoFormat!)?.pointee.mSampleRate != sampleRate {
            var description = AudioStreamBasicDescription(
                mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
                mBitsPerChannel: 32, mReserved: 0)
            stereoFormat = nil
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                           formatDescriptionOut: &stereoFormat)
        }
        guard let stereoFormat else { return nil }
        let length = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: length, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: stereoFormat,
                                                             sampleCount: frames, presentationTimeStamp: time,
                                                             packetDescriptions: nil, sampleBufferOut: &sample)
        return sample
    }

    /// RMS level of a float PCM buffer, mapped from -50…0 dBFS to 0…1.
    private static func level(of sample: CMSampleBuffer) -> Double {
        var blockBuffer: CMBlockBuffer?
        var list = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: nil, bufferListOut: &list,
            bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &blockBuffer)
        guard status == noErr, let data = list.mBuffers.mData else { return 0 }
        let count = Int(list.mBuffers.mDataByteSize) / MemoryLayout<Float>.size
        guard count > 0 else { return 0 }
        let samples = data.assumingMemoryBound(to: Float.self)
        var sum: Float = 0
        for i in 0..<count { sum += samples[i] * samples[i] }
        let decibels = 20 * log10(max(Double(sqrt(sum / Float(count))), 1e-6))
        return ((decibels + 50) / 50).clamped(0, 1)
    }

    // MARK: Devices

    private func start() {
        if let testSourceURL {
            message = nil
            let source = TestSource(url: testSourceURL)
            testSource = source
            signal.selectTestSource(size: nil, fps: nil)
            Task { @MainActor [weak self] in
                let track = try? await AVURLAsset(url: testSourceURL).loadTracks(withMediaType: .video).first
                let size = try? await track?.load(.naturalSize)
                let fps = try? await track?.load(.nominalFrameRate)
                guard let self, self.testSource === source else { return }
                self.signal.selectTestSource(size: size, fps: fps.map(Double.init).flatMap { $0 > 0 ? $0 : nil })
            }
            source.start(on: queue, video: { [weak self] in self?.handleVideo($0) },
                         audio: { [weak self] in self?.handleAudio($0) })
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { _ in
                DispatchQueue.main.async { if self.active { self.start() } }
            }
            return
        default:
            message = "StageView isn't allowed to use the camera. Turn it on in System Settings → Privacy & Security → Camera."
            return
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { if self.active { self.configure() } }
            }
        }
        refreshDevices()
    }

    private func refreshDevices() {
        devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera, .continuityCamera],
            mediaType: .video, position: .unspecified
        ).devices
        microphones = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified
        ).devices
        if testSource == nil {
            message = devices.isEmpty ? "No camera found. Connect a camera or capture device." : nil
            if devices.isEmpty { signal.clear() }
        }

        if microphoneID == nil || !microphones.contains(where: { $0.uniqueID == microphoneID }) {
            // The Mac's current input (System Settings → Sound) is the best first guess.
            microphoneID = (AVCaptureDevice.default(for: .audio) ?? microphones.first)?.uniqueID
        }
        if selectedID == nil || !devices.contains(where: { $0.uniqueID == selectedID }) {
            // Prefer an external camera (the studio camera) over the built-in one.
            selectedID = (devices.first { $0.deviceType == .external } ?? devices.first)?.uniqueID
        } else {
            configure()
        }
    }

    /// The frame rate target or this camera's format choice changed: switch now, or after the
    /// recording (a format change mid-recording would break the files).
    private func formatSettingsChanged() {
        guard testSource == nil, let camera = devices.first(where: { $0.uniqueID == selectedID }) else { return }
        let override = formatStore.override(for: camera.uniqueID)
        let decision = FormatPicker.decide(options: CameraSignalInfo.formats(of: camera), target: frameRateTarget.fps,
                                           override: override, active: signal.active, isRecording: isRecording)
        signal.setOverride(override, unavailable: decision.overrideUnavailable)
        if isRecording {
            signal.setPending(decision.pending ? decision.choice : nil)
        } else if decision.applyNow {
            configure()
        }
    }

    /// The formats the selected camera offers (also while the camera is off), or the test video's.
    var selectedFormats: [CameraFormatOption] {
        guard testSource == nil, let camera = devices.first(where: { $0.uniqueID == selectedID }) else { return signal.formats }
        return CameraSignalInfo.formats(of: camera)
    }

    /// The format picked by hand for the selected camera; nil means automatic.
    var formatOverride: FormatChoice? {
        selectedID.flatMap(formatStore.override(for:))
    }

    /// The format the selected camera would get automatically at the current frame rate target.
    var automaticFormat: FormatChoice? {
        FormatPicker.best(selectedFormats, target: frameRateTarget.fps)
    }

    /// Picks a format for the current camera by hand (nil goes back to automatic). Remembered per camera.
    func setFormatOverride(_ choice: FormatChoice?) {
        guard let id = selectedID, testSource == nil else { return }
        objectWillChange.send()
        formatStore.setOverride(choice, for: id)
        formatSettingsChanged()
    }

    private func configure() {
        guard active, testSource == nil, !isRecording,
              let camera = devices.first(where: { $0.uniqueID == selectedID }) else { return }
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            ? microphones.first { $0.uniqueID == microphoneID } : nil

        // The camera's format: the best it offers for the frame rate target, or the one picked
        // by hand. A camera with a single format (the Canon R8 over USB) is left exactly as before.
        let options = CameraSignalInfo.formats(of: camera)
        let override = formatStore.override(for: camera.uniqueID)
        let decision = FormatPicker.decide(options: options, target: frameRateTarget.fps, override: override,
                                           active: nil, isRecording: false)
        var explicit: (AVCaptureDevice.Format, CMTime)?
        if let choice = decision.choice,
           !(options.count == 1 && override == nil && abs(choice.fps - options[0].maxFPS) < 0.1) {
            explicit = CameraSignalInfo.deviceFormat(for: choice, in: camera)
        }
        signal.select(device: camera, formats: options, override: override, decision: decision)
        let signal = signal

        queue.async { [session, videoOutput, audioOutput] in
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            for device in [camera, microphone].compactMap({ $0 }) {
                if let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) {
                    session.addInput(input)
                }
            }
            for output in [videoOutput, audioOutput] as [AVCaptureOutput]
            where !session.outputs.contains(output) && session.canAddOutput(output) {
                session.addOutput(output)
            }
            session.sessionPreset = session.canSetSessionPreset(.high) ? .high : session.sessionPreset
            session.commitConfiguration()
            // Setting activeFormat takes the camera out of the session preset's hands (on iOS
            // that's .inputPriority; macOS does it implicitly). It's set after the session has
            // applied .high to the new input, and the lock is held until the session is running
            // so starting it doesn't put the preset's format back.
            var locked = false
            if let (format, duration) = explicit, (try? camera.lockForConfiguration()) != nil {
                locked = true
                camera.activeFormat = format
                camera.activeVideoMinFrameDuration = duration
                camera.activeVideoMaxFrameDuration = duration
            }
            if !session.isRunning { session.startRunning() }
            if locked { camera.unlockForConfiguration() }
            let active = CameraSignalInfo.activeChoice(of: camera)
            signal.probe.reset(nominalFPS: active?.fps)
            DispatchQueue.main.async { signal.configured(active: active) }
        }
    }
}

extension Comparable {
    func clamped(_ low: Self, _ high: Self) -> Self { min(max(self, low), high) }
}

private final class CaptureHandler: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                                    AVCaptureAudioDataOutputSampleBufferDelegate {
    let video: (CMSampleBuffer) -> Void
    let audio: (CMSampleBuffer) -> Void
    let dropped: (SignalProbe.DropReason) -> Void

    init(video: @escaping (CMSampleBuffer) -> Void, audio: @escaping (CMSampleBuffer) -> Void,
         dropped: @escaping (SignalProbe.DropReason) -> Void) {
        self.video = video
        self.audio = audio
        self.dropped = dropped
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureVideoDataOutput { video(sampleBuffer) } else { audio(sampleBuffer) }
    }

    /// A camera frame StageView didn't get to: late (still busy with the last one), out of
    /// buffers (frames held too long), or a break in the camera's stream.
    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output is AVCaptureVideoDataOutput else { return }
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil) as? String
        let late: String = kCMSampleBufferDroppedFrameReason_FrameWasLate as String
        let outOfBuffers: String = kCMSampleBufferDroppedFrameReason_OutOfBuffers as String
        let discontinuity: String = kCMSampleBufferDroppedFrameReason_Discontinuity as String
        if reason == late {
            dropped(.late)
        } else if reason == outOfBuffers {
            dropped(.outOfBuffers)
        } else if reason == discontinuity {
            dropped(.discontinuity)
        } else {
            dropped(.other)
        }
    }
}

/// Sample buffers are immutable once made, so handing one to the capture queue is safe.
private struct SampleBox: @unchecked Sendable {
    let sample: CMSampleBuffer
}

/// Plays a video file in a loop as if it were the camera and microphone, with live timestamps.
private final class TestSource: @unchecked Sendable {
    private let url: URL
    private var task: Task<Void, Never>?

    init(url: URL) {
        self.url = url
    }

    func start(on queue: DispatchQueue, video: @escaping (CMSampleBuffer) -> Void, audio: @escaping (CMSampleBuffer) -> Void) {
        let url = url
        task = Task.detached(priority: .userInitiated) {
            var clockOffset: CMTime?
            var loopStart = CMTime.zero
            while !Task.isCancelled {
                let asset = AVURLAsset(url: url)
                guard let reader = try? AVAssetReader(asset: asset),
                      let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else { return }
                let videoOut = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
                reader.add(videoOut)
                var audioOut: AVAssetReaderTrackOutput?
                if let audioTrack = try? await asset.loadTracks(withMediaType: .audio).first {
                    let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
                        AVLinearPCMIsNonInterleaved: false, AVSampleRateKey: 48_000])
                    reader.add(output)
                    audioOut = output
                }
                guard reader.startReading() else { return }
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                if clockOffset == nil { clockOffset = now }
                var nextVideo = videoOut.copyNextSampleBuffer()
                var nextAudio = audioOut?.copyNextSampleBuffer()
                var lastTime = CMTime.zero
                while !Task.isCancelled, nextVideo != nil || nextAudio != nil {
                    let videoTime = nextVideo.map(CMSampleBufferGetPresentationTimeStamp) ?? .positiveInfinity
                    let audioTime = nextAudio.map(CMSampleBufferGetPresentationTimeStamp) ?? .positiveInfinity
                    let isVideo = videoTime <= audioTime
                    guard let sample = isVideo ? nextVideo : nextAudio, let offset = clockOffset else { break }
                    let time = isVideo ? videoTime : audioTime
                    let hostTime = offset + loopStart + time
                    let wait = (hostTime - CMClockGetTime(CMClockGetHostTimeClock())).seconds
                    if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                    if let retimed = Self.shifted(sample, by: offset + loopStart) {
                        let box = SampleBox(sample: retimed)
                        queue.async { isVideo ? video(box.sample) : audio(box.sample) }
                    }
                    let duration = CMSampleBufferGetDuration(sample)
                    lastTime = max(lastTime, duration.isNumeric ? time + duration : time)
                    if isVideo { nextVideo = videoOut.copyNextSampleBuffer() } else { nextAudio = audioOut?.copyNextSampleBuffer() }
                }
                loopStart = loopStart + lastTime
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private static func shifted(_ sample: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timings = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(count, 1))
        CMSampleBufferGetSampleTimingInfoArray(sample, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count)
        for i in timings.indices {
            timings[i].presentationTimeStamp = timings[i].presentationTimeStamp + offset
            if timings[i].decodeTimeStamp.isValid { timings[i].decodeTimeStamp = timings[i].decodeTimeStamp + offset }
        }
        var output: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timings, sampleBufferOut: &output)
        return output
    }
}

/// The separate camera window: the program feed, large.
struct CameraView: View {
    @EnvironmentObject var camera: CameraController

    var body: some View {
        ProgramView(display: camera.display, operatorPreview: true)
            .background(Color.black)
            .overlay(alignment: .topLeading) { LookBeforeBadge(look: camera.pictureLook) }
            .overlay {
                if let message = camera.message {
                    Text(message)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            }
            .frame(minWidth: 420, minHeight: 240)
            .onAppear { camera.activate() }
            .onDisappear { camera.deactivate() }
    }
}
