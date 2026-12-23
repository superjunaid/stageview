import XCTest
@testable import StageView

/// Runs the cover picker on real recordings, for checking by eye. Skipped unless
/// STAGEVIEW_COVER_FILES lists movie files (separated by "|"); covers go to STAGEVIEW_COVER_OUT
/// (or the temporary folder). No footage is part of the repository.
final class TakeCoverFootageTests: XCTestCase {
    func testCoverOnRealFootage() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let list = environment["STAGEVIEW_COVER_FILES"], !list.isEmpty else {
            throw XCTSkip("Set STAGEVIEW_COVER_FILES to run the cover picker on real takes.")
        }
        let out = URL(fileURLWithPath: environment["STAGEVIEW_COVER_OUT"] ?? NSTemporaryDirectory(), isDirectory: true)
        for path in list.split(separator: "|").map(String.init) {
            let movie = URL(fileURLWithPath: path)
            let started = Date()
            let read = try await CoverAnalyzer.frames(of: movie)
            let analysed = Date().timeIntervalSince(started)
            let candidates = CoverTracker().track(read.frames)
            let seen = candidates.compactMap(\.presenter)
            func stats(_ name: String, _ values: [Double]) {
                guard !values.isEmpty else { return }
                let s = values.sorted()
                func p(_ q: Double) -> String { String(format: "%.3f", s[min(s.count - 1, Int(Double(s.count) * q))]) }
                print("  \(name): p5 \(p(0.05)) p25 \(p(0.25)) p50 \(p(0.5)) p75 \(p(0.75)) p95 \(p(0.95))")
            }
            print("COVER \(movie.lastPathComponent): \(read.frames.count) frames in \(String(format: "%.1f", analysed)) s, "
                  + "duration \(String(format: "%.1f", read.duration)) s")
            print("  frames with 2+ faces: \(read.frames.filter { $0.faces.count > 1 }.count), presenter seen: \(seen.count)")
            stats("presenter x", seen.map { Double($0.box.midX) })
            stats("other face x", zip(read.frames, candidates).flatMap { frame, candidate in
                frame.faces.filter { $0 != candidate.presenter }.map { Double($0.box.midX) }
            })
            stats("quality", seen.map(\.quality))
            stats("left eye", seen.compactMap(\.leftEye))
            stats("right eye", seen.compactMap(\.rightEye))
            stats("smile", seen.map(\.smile))
            stats("mouth open", seen.map(\.mouthOpen))
            stats("yaw", seen.map(\.yaw))
            stats("roll", seen.map(\.roll))
            stats("pitch", seen.map(\.pitch))

            if environment["STAGEVIEW_COVER_CSV"] != nil {
                var csv = "time,quality,left,right,smile,mouth,yaw,roll,pitch,others\n"
                for c in candidates {
                    guard let f = c.presenter else { continue }
                    csv += [c.time, f.quality, f.leftEye ?? -1, f.rightEye ?? -1, f.smile, f.mouthOpen, f.yaw, f.roll, f.pitch,
                            Double(c.otherFaces)].map { String(format: "%.3f", $0) }.joined(separator: ",") + "\n"
                }
                try csv.write(to: out.appendingPathComponent("\(movie.deletingPathExtension().lastPathComponent).csv"),
                              atomically: true, encoding: .utf8)
            }
            // With STAGEVIEW_COVER_FINISH set, finish the take first and pick from the part kept,
            // as starring a take does.
            var window: ClosedRange<Double>?
            if environment["STAGEVIEW_COVER_FINISH"] != nil, #available(macOS 26, *) {
                let finishStarted = Date()
                let finished = try await Finishing.finish(
                    take: movie, to: out.appendingPathComponent("\(movie.deletingPathExtension().lastPathComponent).mp4"),
                    loudnessTarget: -14)
                window = finished.trimmedStart...(finished.trimmedStart + finished.duration)
                print("  FINISHED in \(String(format: "%.1f", Date().timeIntervalSince(finishStarted))) s, kept "
                      + String(format: "%.2f...%.2f s", window!.lowerBound, window!.upperBound))
            }
            let output = out.appendingPathComponent("\(movie.deletingPathExtension().lastPathComponent) (Cover).jpg")
            let result = try await TakeCover.make(take: movie, to: output, window: window)
            print("  RESULT time \(result.time.map { String(format: "%.3f", $0) } ?? "-") score \(result.score ?? -1) "
                  + "source \(result.source.rawValue) elapsed \(String(format: "%.1f", result.elapsed)) s")
            print("  NOTE \(result.note)")
            if let time = result.time, let pick = candidates.first(where: { abs($0.time - time) < 0.001 }) {
                print("  PICKED \(String(describing: pick.presenter)) others \(pick.otherFaces)")
            }
        }
    }
}
