import AVFoundation
import XCTest
@testable import StageView

/// Pause / Resume and Continue This Take: the timestamp math, the running time, sound that
/// stays continuous across a pause, which files join, and real files written by the recorder.
final class RecordingPauseTests: XCTestCase {
    private func t(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 1_000_000_000) }

    private func assertClose(_ a: CMTime?, _ b: Double, accuracy: Double = 1e-6, file: StaticString = #filePath, line: UInt = #line) {
        guard let a else { return XCTFail("nil time", file: file, line: line) }
        XCTAssertEqual(a.seconds, b, accuracy: accuracy, file: file, line: line)
    }

    // MARK: Timeline

    func testOffsetsAcrossSeveralPauses() {
        var timeline = PauseTimeline()
        assertClose(timeline.offset(at: t(5)), 0)
        timeline.pause(at: t(10))
        XCTAssertTrue(timeline.isPaused)
        XCTAssertNil(timeline.offset(at: t(10)))
        XCTAssertNil(timeline.offset(at: t(99)))
        assertClose(timeline.offset(at: t(9.99)), 0)
        timeline.resume(at: t(12.5))
        XCTAssertFalse(timeline.isPaused)
        XCTAssertNil(timeline.offset(at: t(12.49)))
        assertClose(timeline.offset(at: t(12.5)), 2.5)
        timeline.pause(at: t(20))
        timeline.resume(at: t(21))
        timeline.pause(at: t(30))
        timeline.resume(at: t(34))
        assertClose(timeline.offset(at: t(15)), 2.5)
        assertClose(timeline.offset(at: t(25)), 3.5)
        assertClose(timeline.offset(at: t(40)), 7.5)
        XCTAssertNil(timeline.offset(at: t(33)))
        assertClose(timeline.totalPaused, 7.5)
        // In the file: the last moment before each pause meets the first one after it.
        for gap in timeline.gaps {
            let before = gap.start - timeline.offset(at: gap.start - t(0.001))! - t(0.001)
            let after = gap.end - timeline.offset(at: gap.end)!
            XCTAssertEqual((after - before).seconds, 0.001, accuracy: 1e-9)
        }
    }

    func testEveryWriterGetsTheSameOffset() {
        // One timeline for the program, clean, ISO camera and ISO audio files: the same moment
        // gets the same offset whichever file it's going to.
        var timeline = PauseTimeline()
        timeline.pause(at: t(3))
        timeline.resume(at: t(4.2))
        let video = timeline.offset(at: t(5))
        let audio = timeline.pieces(start: t(5), end: t(5.02)).first?.offset
        XCTAssertEqual(video, audio)
    }

    func testPiecesCutAtPauseAndResume() {
        var timeline = PauseTimeline()
        timeline.pause(at: t(1.0))
        // Open pause: only the part before it is kept.
        XCTAssertEqual(timeline.pieces(start: t(0.99), end: t(1.01)).count, 1)
        assertClose(timeline.pieces(start: t(0.99), end: t(1.01)).first?.end, 1.0)
        XCTAssertTrue(timeline.pieces(start: t(1.5), end: t(1.6)).isEmpty)
        timeline.resume(at: t(2.0))
        let straddling = timeline.pieces(start: t(1.99), end: t(2.01))
        XCTAssertEqual(straddling.count, 1)
        assertClose(straddling.first?.start, 2.0)
        assertClose(straddling.first?.offset, 1.0)
        // A buffer spanning a whole (short) pause keeps both ends.
        var short = PauseTimeline()
        short.pause(at: t(1.0))
        short.resume(at: t(1.005))
        let both = short.pieces(start: t(0.99), end: t(1.02))
        XCTAssertEqual(both.count, 2)
        assertClose(both[0].end, 1.0)
        assertClose(both[1].start, 1.005)
        assertClose(both[1].offset, 0.005)
    }

    func testResumeBeforePauseStartIsClamped() {
        var timeline = PauseTimeline()
        timeline.pause(at: t(2))
        timeline.resume(at: t(1))
        assertClose(timeline.totalPaused, 0)
        assertClose(timeline.offset(at: t(3)), 0)
    }

    // MARK: Clock

    func testElapsedLeavesOutPausedTime() {
        let start = Date(timeIntervalSince1970: 1000)
        var clock = RecordingClock(started: start)
        XCTAssertEqual(clock.elapsed(at: start + 10), 10, accuracy: 1e-9)
        clock.pause(at: start + 10)
        XCTAssertTrue(clock.isPaused)
        XCTAssertEqual(clock.elapsed(at: start + 25), 10, accuracy: 1e-9)
        XCTAssertEqual(clock.pausedFor(at: start + 25), 15, accuracy: 1e-9)
        clock.resume(at: start + 25)
        XCTAssertEqual(clock.elapsed(at: start + 30), 15, accuracy: 1e-9)
        clock.pause(at: start + 40)
        clock.pause(at: start + 45)  // Already paused: no change.
        clock.resume(at: start + 50)
        XCTAssertEqual(clock.elapsed(at: start + 60), 35, accuracy: 1e-9)
        XCTAssertEqual(clock.pausedTotal, 25, accuracy: 1e-9)
        XCTAssertEqual(RecordingClock.format(3725), "1:02:05")
    }

    // MARK: Remote

    func testPauseRequests() {
        XCTAssertEqual(PauseRequest(state: nil), .toggle)
        XCTAssertEqual(PauseRequest(state: "ON"), .on)
        XCTAssertEqual(PauseRequest(state: "off"), .off)
        XCTAssertEqual(PauseRequest(state: "toggle"), .toggle)
        XCTAssertEqual(PauseRequest(state: "maybe"), .toggle)
        XCTAssertNil(PauseRequest.toggle.target(isRecording: false, isPaused: false))
        XCTAssertEqual(PauseRequest.toggle.target(isRecording: true, isPaused: false), true)
        XCTAssertEqual(PauseRequest.toggle.target(isRecording: true, isPaused: true), false)
        XCTAssertEqual(PauseRequest.on.target(isRecording: true, isPaused: false), true)
        XCTAssertNil(PauseRequest.on.target(isRecording: true, isPaused: true))
        XCTAssertEqual(PauseRequest.off.target(isRecording: true, isPaused: true), false)
        XCTAssertNil(PauseRequest.off.target(isRecording: true, isPaused: false))
        XCTAssertTrue(RemoteServer.actions.contains("record-pause"))
        XCTAssertTrue(RemoteServer.actions.contains("record"))
        let recording = StreamDeckCatalog.groups.first { $0.title == "Recording" }?.links.map(\.action) ?? []
        XCTAssertTrue(recording.contains("record-pause"))
        XCTAssertTrue(recording.contains("record-pause&state=on"))
        XCTAssertTrue(recording.contains("record-pause&state=off"))
    }

    // MARK: Audio across a pause

    /// Interleaved float PCM with a ramp, so each sample says where it came from.
    private func audio(at start: Int, frames: Int, channels: Int = 2, base: Double = 0) -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(4 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        var values = [Float](repeating: 0, count: frames * channels)
        for frame in 0..<frames {
            // A quiet tone, plus the sample's index in the low bits of the first channel.
            let index = start + frame
            values[frame * channels] = Float(index)
            for channel in 1..<max(channels, 1) where channel < channels {
                values[frame * channels + channel] = Float(sin(Double(index) * 2 * .pi * 440 / 48_000) * 0.1)
            }
        }
        let length = values.count * 4
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &block)
        values.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: length) }
        var sample: CMSampleBuffer?
        let pts = CMTime(seconds: base, preferredTimescale: 1_000_000_000) + CMTime(value: CMTimeValue(start), timescale: 48_000)
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!,
                                                             sampleCount: frames, presentationTimeStamp: pts,
                                                             packetDescriptions: nil, sampleBufferOut: &sample)
        return sample!
    }

    private func firstValue(_ sample: CMSampleBuffer) -> Float {
        var list = AudioBufferList()
        var block: CMBlockBuffer?
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sample, bufferListSizeNeededOut: nil, bufferListOut: &list,
                                                                bufferListSize: MemoryLayout<AudioBufferList>.size,
                                                                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                flags: 0, blockBufferOut: &block)
        return list.mBuffers.mData!.assumingMemoryBound(to: Float.self)[0]
    }

    func testAudioStaysContinuousAcrossPauses() {
        // Pauses that don't fall on buffer edges (or on whole samples).
        var timeline = PauseTimeline()
        timeline.pause(at: t(1.010_31))
        timeline.resume(at: t(2.500_007))
        timeline.pause(at: t(3.2))
        timeline.resume(at: t(3.207))  // shorter than one buffer
        var output: [CMSampleBuffer] = []
        let size = 1024
        for start in stride(from: 0, to: 48_000 * 5, by: size) {
            let buffer = audio(at: start, frames: size)
            let time = CMSampleBufferGetPresentationTimeStamp(buffer)
            for piece in timeline.pieces(start: time, end: time + Recorder.duration(of: buffer)) {
                if let slice = Recorder.slice(buffer, from: piece.start, to: piece.end, movedEarlierBy: piece.offset) {
                    output.append(slice)
                }
            }
        }
        // Back to back, as AAC writes them: each piece starts where the one before ends, so
        // nothing is filled with silence and nothing drifts.
        var total = 0
        for (previous, next) in zip(output, output.dropFirst()) {
            let end = CMSampleBufferGetPresentationTimeStamp(previous) + Recorder.duration(of: previous)
            let gap = (CMSampleBufferGetPresentationTimeStamp(next) - end).seconds
            XCTAssertEqual(gap, 0, accuracy: 1.0 / 48_000, "gap between pieces")
        }
        for piece in output { total += CMSampleBufferGetNumSamples(piece) }
        let source = Double((48_000 * 5 + size - 1) / size * size)  // whole buffers
        let expected = source - (1.489_697 + 0.007) * 48_000
        XCTAssertEqual(Double(total), expected, accuracy: 3)
        // The first sound after the resume is the sound at the resume point, not before it.
        let resumed = output.first { CMSampleBufferGetPresentationTimeStamp($0).seconds > 1.0 && firstValue($0) > 48_000 * 2 }!
        XCTAssertEqual(Double(firstValue(resumed)), (2.500_007 * 48_000).rounded(), accuracy: 1)
        assertClose(CMSampleBufferGetPresentationTimeStamp(resumed), 1.010_31, accuracy: 1.0 / 48_000)
    }

    // MARK: Join plan

    private let take = TakeJoin.Files(program: URL(fileURLWithPath: "/m/Intro.mov"),
                                      clean: URL(fileURLWithPath: "/m/Intro (clean).mov"),
                                      isoCamera: URL(fileURLWithPath: "/m/Intro ISO Camera.mov"),
                                      isoAudio: URL(fileURLWithPath: "/m/Intro ISO Audio.wav"))
    private let hd = TakeJoin.Format(size: CGSize(width: 1920, height: 1080), frameRate: 30,
                                     audio: .init(sampleRate: 48_000, channels: 2), isoAudio: .init(sampleRate: 48_000, channels: 2))

    func testPartFilesSitNextToTheTake() {
        let part = take.part(2)
        XCTAssertEqual(part.program.lastPathComponent, "Intro (part 2).mov")
        XCTAssertEqual(part.clean?.lastPathComponent, "Intro (clean) (part 2).mov")
        XCTAssertEqual(part.isoCamera?.lastPathComponent, "Intro ISO Camera (part 2).mov")
        XCTAssertEqual(part.isoAudio?.lastPathComponent, "Intro ISO Audio (part 2).wav")
        XCTAssertNil(TakeJoin.Files(program: take.program).part(3).clean)
    }

    func testJoinPlanCoversEveryFile() throws {
        let jobs = try TakeJoin.plan(take: take, takeFormat: hd, part: take.part(2), partFormat: hd, exists: { _ in true }).get()
        XCTAssertEqual(jobs.map(\.kind), [.program, .clean, .isoCamera, .isoAudio])
        XCTAssertEqual(jobs[0].parts, [take.program, take.part(2).program])
        XCTAssertEqual(jobs[0].destination, take.program)
        XCTAssertNotEqual(jobs[0].temporary, take.program)
        XCTAssertEqual(jobs[3].temporary.pathExtension, "wav")
        XCTAssertEqual(Set(jobs.map(\.temporary)).count, 4)
    }

    func testJoinPlanRefusesFormatChanges() {
        var uhd = hd
        uhd.size = CGSize(width: 3840, height: 2160)
        guard case .failure(.formatChanged(let reason)) = TakeJoin.plan(take: take, takeFormat: hd, part: take.part(2),
                                                                          partFormat: uhd, exists: { _ in true }) else {
            return XCTFail("a size change should be refused")
        }
        XCTAssertTrue(reason.contains("1920×1080 to 3840×2160"), reason)
        var fps = hd
        fps.frameRate = 60
        XCTAssertNotNil(TakeJoin.mismatch(take: hd, now: fps))
        fps.frameRate = nil  // Unknown (the test video): not a reason to refuse.
        XCTAssertNil(TakeJoin.mismatch(take: hd, now: fps))
        var mono = hd
        mono.audio = .init(sampleRate: 44_100, channels: 1)
        XCTAssertEqual(TakeJoin.mismatch(take: hd, now: mono),
                       "The microphone changed (48 kHz stereo then, 44.1 kHz mono now), so this take can't be continued. Record a new take.")
        XCTAssertNil(TakeJoin.mismatch(take: hd, now: hd))
    }

    func testJoinPlanRefusesMissingFiles() {
        let missing = take.part(2).clean!
        guard case .failure(.missing(let name)) = TakeJoin.plan(take: take, takeFormat: hd, part: take.part(2), partFormat: hd,
                                                                 exists: { $0 != missing }) else {
            return XCTFail("a missing part should be refused")
        }
        XCTAssertEqual(name, missing.lastPathComponent)
        var fewer = take.part(2)
        fewer.isoCamera = nil
        if case .success = TakeJoin.plan(take: take, takeFormat: hd, part: fewer, partFormat: hd, exists: { _ in true }) {
            XCTFail("a part without the ISO camera file can't join")
        }
    }

    func testPrompterGoesBackToTheStartOfTheLine() {
        let script = PrompterScript(markdown: "# Title\nFirst line has five words\nSecond line here\n", fallbackTitle: "x")
        XCTAssertEqual(script.lineStart(for: 0), 0)
        XCTAssertEqual(script.lineStart(for: 3), 0)
        XCTAssertEqual(script.lineStart(for: 6), 5)
        XCTAssertEqual(script.lineStart(for: 8), 8)  // The end of the script stays the end.
        XCTAssertEqual(script.lineStart(for: 99), 8)
    }

    // MARK: Real files

    private func frame(width: Int = 320, height: Int = 180) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        memset(CVPixelBufferGetBaseAddress(buffer!), 0x80, CVPixelBufferGetDataSize(buffer!))
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        return buffer!
    }

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stageview-pause-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Feeds `seconds` of camera (30 fps) and microphone (1024-sample buffers, arriving 40 ms
    /// ahead of the camera like a real microphone can) to a recorder, the way the capture queue
    /// does, with pause and resume asked for at the given times.
    private func record(_ recorder: Recorder, seconds: Double, base: Double = 1000,
                        commands: [(at: Double, pause: Bool)] = []) -> (first: Double, last: Double) {
        enum Event { case video(Int), audio(Int), command(Bool) }
        var events: [(time: Double, event: Event)] = []
        for i in 0..<Int(seconds * 30) { events.append((Double(i) / 30, .video(i))) }
        for start in stride(from: 0, to: Int(seconds * 48_000), by: 1024) {
            events.append((Double(start) / 48_000 - 0.04, .audio(start)))
        }
        for command in commands { events.append((command.at, .command(command.pause))) }
        events.sort { $0.time < $1.time }
        let picture = frame()
        var stereo: CMAudioFormatDescription?
        var mono: CMAudioFormatDescription?
        var first = -1.0, last = 0.0
        for (_, event) in events {
            switch event {
            case .video(let i):
                let time = t(base) + CMTime(value: CMTimeValue(i), timescale: 30)
                recorder.appendVideo(program: picture, clean: picture, at: time, audioFormat: stereo, rawAudioFormat: mono)
                if first < 0 { first = time.seconds - base }
                last = time.seconds - base
                usleep(1500)
            case .audio(let start):
                let raw = audio(at: start, frames: 1024, channels: 1, base: base)
                mono = CMSampleBufferGetFormatDescription(raw)
                recorder.appendRawAudio(raw)
                let voice = audio(at: start, frames: 1024, channels: 2, base: base)
                stereo = CMSampleBufferGetFormatDescription(voice)
                recorder.appendAudio(voice)
            case .command(let pause):
                if pause { recorder.pause() } else { recorder.resume() }
            }
        }
        return (first, last)
    }

    private func finish(_ recorder: Recorder) {
        let done = expectation(description: "finished")
        recorder.finish { ok in
            XCTAssertTrue(ok)
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
    }

    private func durations(_ url: URL) async throws -> (asset: Double, video: Double?, audio: Double?) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let video = try await asset.loadTracks(withMediaType: .video).first
        let audio = try await asset.loadTracks(withMediaType: .audio).first
        let videoRange = try await video?.load(.timeRange)
        let audioRange = try await audio?.load(.timeRange)
        return (try await asset.load(.duration).seconds, videoRange?.duration.seconds, audioRange?.duration.seconds)
    }

    private func files(in folder: URL, name: String) -> TakeJoin.Files {
        TakeJoin.Files(program: folder.appendingPathComponent("\(name).mov"),
                       clean: folder.appendingPathComponent("\(name) (clean).mov"),
                       isoCamera: folder.appendingPathComponent("\(name) ISO Camera.mov"),
                       isoAudio: folder.appendingPathComponent("\(name) ISO Audio.wav"))
    }

    func testRecorderPausedTwiceWritesRecordedMinusPaused() async throws {
        let names = files(in: try folder(), name: "Paused")
        let recorder = Recorder(files: names, frameRate: 30)
        let span = record(recorder, seconds: 8, commands: [(2.0, true), (3.0, false), (4.5, true), (6.0, false)])
        XCTAssertFalse(recorder.isPaused)
        XCTAssertEqual(recorder.timeline.gaps.count, 2)
        let paused = recorder.timeline.totalPaused.seconds
        XCTAssertEqual(paused, 2.5, accuracy: 0.1)
        finish(recorder)
        XCTAssertEqual(recorder.silenceFilled, 0, "no silence is put in across a pause")

        let frameLength = 1.0 / 30
        let recorded = span.last + frameLength - span.first
        for url in [names.program, names.clean!, names.isoCamera!] {
            let d = try await durations(url)
            XCTAssertEqual(d.video ?? 0, recorded - paused, accuracy: frameLength + 0.001, url.lastPathComponent)
            if let audio = d.audio {
                XCTAssertEqual(audio, d.video ?? 0, accuracy: frameLength, "sound and picture match in \(url.lastPathComponent)")
            }
        }
        let program = try await durations(names.program)
        XCTAssertNotNil(program.audio)
        let iso = try await durations(names.isoAudio!)
        XCTAssertEqual(iso.audio ?? 0, program.video ?? 0, accuracy: frameLength + 0.05, "ISO audio lines up")
        XCTAssertEqual(recorder.format?.size, CGSize(width: 320, height: 180))
        XCTAssertEqual(recorder.format?.audio, .init(sampleRate: 48_000, channels: 2))
        XCTAssertEqual(recorder.format?.isoAudio, .init(sampleRate: 48_000, channels: 1))
    }

    func testStopWhilePausedFinishesTheFiles() async throws {
        let names = files(in: try folder(), name: "Stopped")
        let recorder = Recorder(files: names, frameRate: 30)
        _ = record(recorder, seconds: 3, commands: [(1.5, true)])
        XCTAssertTrue(recorder.isPaused)
        finish(recorder)
        let d = try await durations(names.program)
        XCTAssertEqual(d.video ?? 0, 1.5, accuracy: 0.1)
        XCTAssertEqual(d.audio ?? 0, d.video ?? 0, accuracy: 1.0 / 30)
    }

    func testContinueJoinsEveryFileWithoutLosingAnything() async throws {
        let dir = try folder()
        let takeFiles = files(in: dir, name: "Take")
        let first = Recorder(files: takeFiles, frameRate: 30)
        _ = record(first, seconds: 2)
        finish(first)
        let partFiles = takeFiles.part(2)
        let second = Recorder(files: partFiles, frameRate: 30)
        _ = record(second, seconds: 3, base: 2000)
        finish(second)
        let before = try await durations(takeFiles.program)
        let part = try await durations(partFiles.program)

        let jobs = try TakeJoin.plan(take: takeFiles, takeFormat: first.format!, part: partFiles, partFormat: second.format!).get()
        try await TakeJoin.join(jobs)
        // Nothing replaced until every file has joined.
        for job in jobs {
            XCTAssertTrue(FileManager.default.fileExists(atPath: job.temporary.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: job.parts[1].path))
        }
        try TakeJoin.commit(jobs)
        for job in jobs {
            XCTAssertFalse(FileManager.default.fileExists(atPath: job.temporary.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: job.parts[1].path), "the part is removed once joined")
        }
        let joined = try await durations(takeFiles.program)
        XCTAssertEqual(joined.video ?? 0, (before.video ?? 0) + (part.video ?? 0), accuracy: 0.05)
        XCTAssertEqual(joined.audio ?? 0, joined.video ?? 0, accuracy: 1.0 / 30)
        let clean = try await durations(takeFiles.clean!)
        XCTAssertEqual(clean.video ?? 0, joined.video ?? 0, accuracy: 0.05)
        let isoCamera = try await durations(takeFiles.isoCamera!)
        XCTAssertEqual(isoCamera.video ?? 0, joined.video ?? 0, accuracy: 0.05)
        let isoAudio = try await durations(takeFiles.isoAudio!)
        XCTAssertEqual(isoAudio.audio ?? 0, joined.video ?? 0, accuracy: 0.1)
    }

    func testFailedJoinKeepsBothParts() async throws {
        let dir = try folder()
        let takeFiles = TakeJoin.Files(program: dir.appendingPathComponent("A.mov"))
        let first = Recorder(files: takeFiles, frameRate: 30)
        _ = record(first, seconds: 1)
        finish(first)
        // Not a movie: the join fails.
        let bad = dir.appendingPathComponent("A (part 2).mov")
        try Data("not a movie".utf8).write(to: bad)
        let jobs = try TakeJoin.plan(take: takeFiles, takeFormat: first.format!, part: TakeJoin.Files(program: bad),
                                     partFormat: first.format!).get()
        do {
            try await TakeJoin.join(jobs)
            XCTFail("joining a broken part should fail")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: takeFiles.program.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: bad.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: jobs[0].temporary.path))
    }
}
