import XCTest
@testable import StageView

/// The finishing preset StageView shares with PodGlue.
final class FinishingPresetTests: PodGlueEpisodeTestCase {
    private func data(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
        var preset = FakeEpisode.preset
        change(&preset)
        return try JSONSerialization.data(withJSONObject: preset)
    }

    private func preset(loudness: Double) -> [String: Any] {
        FakeEpisode.preset.merging(["loudness": ["targetLufs": loudness, "truePeakDb": -1.5, "podcastAudioLufs": -16]]) { $1 }
    }

    func testWhatPodGlueServesNowIsWhatStageViewAlreadyDoes() throws {
        XCTAssertEqual(FinishingPreset.read(try data()), .usable(.builtIn))
        XCTAssertEqual(FinishingPreset.builtIn.loudness.truePeakDb - 0.5, -2, "the limiter's ceiling is unchanged")
    }

    func testValuesAreChecked() throws {
        XCTAssertEqual(FinishingPreset.read(try data { $0["version"] = 0 }), .invalid)
        XCTAssertEqual(FinishingPreset.read(Data(#"{"version":9,"shape":"new"}"#.utf8)), .invalid, "another shape")
        XCTAssertEqual(FinishingPreset.read(Data("not json".utf8)), .invalid)
        XCTAssertEqual(FinishingPreset.read(try data { $0["highPass"] = nil }), .invalid)
        let bad: [(inout FinishingPreset) -> Void] = [
            { $0.loudness.targetLufs = 3 }, { $0.loudness.truePeakDb = 1 }, { $0.loudness.podcastAudioLufs = -90 },
            { $0.highPass.cutoffHz = 5000 }, { $0.captions.wordsPerChunk = 0 }, { $0.captions.holdAfterSeconds = -1 },
            { $0.captions.font.sizePx = 900 }, { $0.captions.font.weight = "thin" }, { $0.captions.color = "white" },
            { $0.captions.shadow.opacity = 2 }, { $0.captions.maxWidthPx = 5000 }, { $0.vertical.aspect = "1:1" },
            { $0.vertical.widthPx = 720 }, { $0.vertical.captionCenterYPx = 4000 }, { $0.loudness.targetLufs = .nan },
        ]
        for (index, change) in bad.enumerated() {
            var preset = FinishingPreset.builtIn
            change(&preset)
            XCTAssertFalse(preset.isUsable, "\(index)")
        }
    }

    func testAChangedPresetIsUsedAndKeptForOffline() async throws {
        server.preset = preset(loudness: -15)
        await studio.loadFinishingPreset()?.value
        XCTAssertEqual(MockHTTP.requests.map { "\($0.method) \($0.path)" }, ["GET \(apiPrefix)/finishing-preset"])
        XCTAssertEqual(library.finishingPreset.loudness.targetLufs, -15)

        // Next launch, offline: the last good one.
        MockHTTP.reset { _ in throw URLError(.notConnectedToInternet) }
        let next = makeStudio(signedIn: true)
        let nextLibrary = ScriptLibrary()
        next.scripts = nextLibrary
        await next.loadFinishingPreset()?.value
        XCTAssertEqual(nextLibrary.finishingPreset.loudness.targetLufs, -15)
    }

    func testABadOneNeverReplacesAGoodOne() async throws {
        server.preset = preset(loudness: -15)
        await studio.loadFinishingPreset()?.value
        server.preset = preset(loudness: 0)
        await studio.loadFinishingPreset()?.value
        XCTAssertEqual(library.finishingPreset.loudness.targetLufs, -15)
        // Nor does one with another shape.
        server.preset = ["version": 9, "shape": "new"]
        await studio.loadFinishingPreset()?.value
        XCTAssertEqual(library.finishingPreset.loudness.targetLufs, -15)
    }

    /// PodGlue raises the version with every change of a value, so a higher one is just a newer preset.
    func testANewVersionReachesStageViewWithoutARelease() async throws {
        server.preset = preset(loudness: -15).merging(["version": 7]) { $1 }
        await studio.loadFinishingPreset()?.value
        XCTAssertEqual(library.finishingPreset.version, 7)
        XCTAssertEqual(library.finishingPreset.loudness.targetLufs, -15)
    }

    func testSignedOutUsesStageViewsOwnAndAsksNothing() async throws {
        server.preset = preset(loudness: -15)
        await studio.loadFinishingPreset()?.value
        studio.signOut()
        XCTAssertEqual(library.finishingPreset, .builtIn)
        let asked = MockHTTP.requests.count
        let signedOut = makeStudio(signedIn: false)
        signedOut.scripts = library
        signedOut.start()
        XCTAssertNil(signedOut.loadFinishingPreset())
        XCTAssertEqual(MockHTTP.requests.count, asked)
        XCTAssertEqual(library.finishingPreset, .builtIn)
    }

    func testThePersonsChoiceWins() throws {
        let saved = UserDefaults.standard.object(forKey: "loudnessTarget")
        defer { UserDefaults.standard.set(saved, forKey: "loudnessTarget") }
        UserDefaults.standard.removeObject(forKey: "loudnessTarget")
        let library = ScriptLibrary()
        XCTAssertEqual(library.loudnessTarget, -14)
        library.finishingPreset.loudness.targetLufs = -15
        XCTAssertEqual(library.loudnessTarget, -15, "nothing picked: the preset")
        XCTAssertNil(UserDefaults.standard.object(forKey: "loudnessTarget"), "a preset is never saved as a choice")
        library.loudnessTarget = -16
        library.finishingPreset.loudness.targetLufs = -13
        XCTAssertEqual(library.loudnessTarget, -16)
        XCTAssertEqual(ScriptLibrary().loudnessTarget, -16, "remembered, as before")
    }

    func testLoudnessChoicesInSettings() {
        XCTAssertEqual(FinishingPreset.builtIn.loudnessOptions(chosen: nil).map(\.label),
                       ["-14 LUFS (YouTube and social)", "-16 LUFS (podcast)"], "as before")
        var preset = FinishingPreset.builtIn
        preset.loudness.targetLufs = -14.5
        XCTAssertEqual(preset.loudnessOptions(chosen: -14).map(\.label),
                       ["-14.5 LUFS (YouTube and social)", "-16 LUFS (podcast)", "-14 LUFS (your choice)"])
    }

    func testCaptionsFollowThePreset() {
        let words = (0..<4).map { Transcription.Word(start: Double($0) * 0.3, end: Double($0) * 0.3 + 0.2, text: "w\($0)") }
        let segment = Transcription.Segment(start: 0, end: 1.2, text: "w0 w1 w2 w3", words: words)
        XCTAssertEqual(VerticalFrame.captions(from: [segment]).map(\.text), ["w0 w1 w2", "w3"])
        var style = FinishingPreset.builtIn.captions
        style.wordsPerChunk = 2
        style.holdAfterSeconds = 1
        let captions = VerticalFrame.captions(from: [segment], style: style)
        XCTAssertEqual(captions.map(\.text), ["w0 w1", "w2 w3"])
        XCTAssertEqual(captions[1].end, 2.1, accuracy: 0.001)
    }
}
