import AVFoundation
import XCTest
@testable import StageView

/// Makes a trailer from a real take, for checking by eye and ear. Skipped unless
/// STAGEVIEW_TRAILER_TAKE is a movie. STAGEVIEW_TRAILER_SCRIPT (its script) lets Clean Up's cuts
/// keep retakes out; STAGEVIEW_TRAILER_RENDER writes the files to STAGEVIEW_TRAILER_OUT (or the
/// temporary folder); STAGEVIEW_TRAILER_LENGTH=45 plans the longer one; STAGEVIEW_TRAILER_MUSIC
/// adds a music bed. Prints the candidates' best and the plan's bites. No footage is part of
/// the repository.
final class TrailerFootageTests: XCTestCase {
    func testTrailerOnRealFootage() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let takePath = environment["STAGEVIEW_TRAILER_TAKE"] else {
            throw XCTSkip("Set STAGEVIEW_TRAILER_TAKE to make a trailer from a real take.")
        }
        let take = URL(fileURLWithPath: takePath)
        let out = URL(fileURLWithPath: environment["STAGEVIEW_TRAILER_OUT"] ?? NSTemporaryDirectory(), isDirectory: true)
        let script = environment["STAGEVIEW_TRAILER_SCRIPT"].flatMap { path in
            (try? String(contentsOf: URL(fileURLWithPath: path), encoding: .utf8)).map { PrompterScript(markdown: $0, fallbackTitle: "Script") }
        }
        let wordsFile = out.appendingPathComponent("\(take.deletingPathExtension().lastPathComponent).words.json")
        var words: [Cleanup.Word]
        if let data = try? Data(contentsOf: wordsFile), let cached = try? JSONDecoder().decode([Cleanup.Word].self, from: data) {
            words = cached
        } else {
            let started = Date()
            words = try await Finishing.words(of: take, language: script?.languageCode)
            print("TRANSCRIBED \(words.count) words in \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
            try JSONEncoder().encode(words).write(to: wordsFile)
        }
        let asset = AVURLAsset(url: take)
        let duration = try await asset.load(.duration).seconds
        let samples = try await Finishing.readMono(asset)
        var kept = [0...duration]
        if let script {
            let plan = Cleanup.plan(script: script, words: words, duration: duration,
                                    levels: Cleanup.Levels(samples: samples, sampleRate: Finishing.sampleRate))
            kept = plan.kept
            print("CLEAN UP: \(plan.summary). \(plan.note ?? "") \(kept.count) kept parts")
        }
        let frames = Trailer.Frames(samples: samples, sampleRate: Finishing.sampleRate)
        let started = Date()
        let input = Trailer.candidates(words: words, kept: kept, duration: duration)
        print(String(format: "CANDIDATES %d from %d sentences, %.0f s of whole sentences", input.candidates.count,
                     input.sentences.count, input.speech))
        for role in Trailer.Role.allCases {
            let best = input.candidates.filter(\.standalone).sorted { ($0.scores[role] ?? 0) > ($1.scores[role] ?? 0) }.prefix(5)
            for candidate in best {
                print(String(format: "  best %@ %.2f  %@ (%.1f s) %@", role.rawValue, candidate.scores[role] ?? 0,
                             Cleanup.clock(candidate.start), candidate.duration, candidate.text))
            }
        }
        let length = Trailer.Length(rawValue: Int(environment["STAGEVIEW_TRAILER_LENGTH"] ?? "") ?? 30) ?? .short
        guard case .plan(var plan) = Trailer.plan(input, kept: kept, duration: duration, length: length, frames: frames,
                                                  title: "Trailer") else {
            print("TOO SHORT for a trailer")
            return
        }
        print(String(format: "PLANNED in %.2f s: %d bites, %.1f s (%@)", Date().timeIntervalSince(started), plan.bites.count,
                     plan.total, plan.warnings.joined(separator: " ")))
        for bite in plan.bites {
            print(String(format: "BITE %@ %@-%@ (%.2f s, cut %.2f-%.2f, fades %.0f/%.0f ms) %@", bite.role.rawValue,
                         Cleanup.clock(bite.start), Cleanup.clock(bite.end), bite.duration, bite.start, bite.end,
                         bite.fadeIn * 1000, bite.fadeOut * 1000, bite.text))
            for alternative in bite.alternatives {
                print(String(format: "    alt %@ (%.1f s) %@", Cleanup.clock(alternative.start), alternative.duration, alternative.text))
            }
        }
        let titleStarted = Date()
        let title = await TrailerTitle.make(for: plan.bites, fallback: take.deletingPathExtension().lastPathComponent,
                                            provider: TrailerTitle.onDevice)
        print(String(format: "TITLE in %.1f s: \"%@\" (%@)", Date().timeIntervalSince(titleStarted), title.title,
                     title.fromModel ? "from the on-device model" : "fallback"))
        plan.title = title.title
        plan.titleFromModel = title.fromModel
        plan.endCardText = environment["STAGEVIEW_TRAILER_LINE"] ?? "Full video out now"
        plan.music = environment["STAGEVIEW_TRAILER_MUSIC"].map { URL(fileURLWithPath: $0) }

        if environment["STAGEVIEW_TRAILER_RENDER"] != nil {
            let name = take.deletingPathExtension().lastPathComponent
            let renderStarted = Date()
            let output = try await TrailerRender.render(
                take: take, plan: plan,
                landscape: out.appendingPathComponent("\(name) (Trailer).mp4"),
                vertical: out.appendingPathComponent("\(name) (Trailer, Vertical).mp4"))
            print(String(format: "RENDERED in %.1f s: %.2f s long, %.1f LUFS", Date().timeIntervalSince(renderStarted),
                         output.duration, output.loudness))
            var at = 0.0
            for bite in plan.bites {
                at += bite.duration
                print(String(format: "JOIN at %.2f s", at))
            }
            // What the trailer itself says, to hear each join in words.
            if #available(macOS 26, *) {
                for segment in try await Transcription.segments(of: output.landscape) {
                    print(String(format: "HEARD %6.2f-%6.2f %@", segment.start, segment.end, segment.text))
                }
            }
        }
    }
}
