import AVFoundation
import XCTest
@testable import StageView

/// Runs Clean Up on a real take, for checking by ear and eye. Skipped unless STAGEVIEW_CLEANUP_TAKE
/// is a movie and STAGEVIEW_CLEANUP_SCRIPT its script. Prints the transcript lined up with the
/// proposed cuts; writes the words (reused next time) and, with STAGEVIEW_CLEANUP_FINISH set, the
/// finished file to STAGEVIEW_CLEANUP_OUT (or the temporary folder). No footage is part of the
/// repository.
final class CleanupFootageTests: XCTestCase {
    func testCleanupOnRealFootage() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let takePath = environment["STAGEVIEW_CLEANUP_TAKE"], let scriptPath = environment["STAGEVIEW_CLEANUP_SCRIPT"] else {
            throw XCTSkip("Set STAGEVIEW_CLEANUP_TAKE and STAGEVIEW_CLEANUP_SCRIPT to run Clean Up on a real take.")
        }
        let take = URL(fileURLWithPath: takePath)
        let out = URL(fileURLWithPath: environment["STAGEVIEW_CLEANUP_OUT"] ?? NSTemporaryDirectory(), isDirectory: true)
        let text = try String(contentsOf: URL(fileURLWithPath: scriptPath), encoding: .utf8)
        let script = PrompterScript(markdown: text, fallbackTitle: "Script")
        let wordsFile = out.appendingPathComponent("\(take.deletingPathExtension().lastPathComponent).words.json")

        var words: [Cleanup.Word]
        if let data = try? Data(contentsOf: wordsFile), let cached = try? JSONDecoder().decode([Cleanup.Word].self, from: data) {
            words = cached
        } else {
            let started = Date()
            words = try await Finishing.words(of: take, language: script.languageCode)
            print("TRANSCRIBED \(words.count) words in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            try JSONEncoder().encode(words).write(to: wordsFile)
        }
        let duration = try await AVURLAsset(url: take).load(.duration).seconds
        let levels = try await Cleanup.Levels(samples: Finishing.readMono(AVURLAsset(url: take)), sampleRate: Finishing.sampleRate)
        let started = Date()
        let plan = Cleanup.plan(script: script, words: words, duration: duration, levels: levels)
        print("PLANNED in \(String(format: "%.2f", Date().timeIntervalSince(started))) s: \(plan.summary). \(plan.note ?? "")")
        for cut in plan.cuts {
            print(String(format: "CUT %2d %@ %7.2f-%7.2f (%5.2f s) conf %.2f %@ | %@", cut.id, cut.apply ? "ON " : "off",
                         cut.start, cut.end, cut.duration, cut.confidence, cut.kind.rawValue, cut.reason))
            print("    ...\(cut.before) [\(cut.removed)] \(cut.after)...")
        }
        let kept = plan.kept
        print(String(format: "KEPT %d segments, %.2f s of %.2f s (%.2f s removed)", kept.count, Cleanup.length(of: kept),
                     duration, plan.removedSeconds))

        if environment["STAGEVIEW_CLEANUP_FINISH"] != nil, #available(macOS 26, *) {
            let output = out.appendingPathComponent("\(take.deletingPathExtension().lastPathComponent) (Cleaned).mp4")
            let finishStarted = Date()
            let result = try await Finishing.finish(take: take, to: output, loudnessTarget: -14, kept: kept,
                                                    language: script.languageCode)
            print(String(format: "FINISHED in %.1f s: %.2f s long, trimmed %.2f/%.2f, %.1f LUFS, opens \"%@\"",
                         Date().timeIntervalSince(finishStarted), result.duration, result.trimmedStart, result.trimmedEnd,
                         result.loudness, result.opening))
            // Where each join lands in the finished file, to check by ear and eye.
            var elapsed = 0.0
            for segment in kept.dropLast() {
                elapsed += segment.upperBound - segment.lowerBound
                print(String(format: "JOIN at %.2f s in the finished file (take %.2f s)", elapsed - result.trimmedStart,
                             segment.upperBound))
            }
        }
    }
}
