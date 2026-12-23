import AVFoundation

/// Puts a cleaned take together for Clean Up's previews: the kept parts of the take, picture and
/// sound, joined with hard cuts in a composition (nothing is decoded or written). Finishing makes
/// the finished file from the same parts (Finishing.compose), with crossfaded sound.
enum CleanupRender {
    /// Fine enough for a 48 kHz sample, so joins land where they were planned.
    static let timescale: CMTimeScale = 48_000

    static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: timescale)
    }

    static func timeRange(_ range: ClosedRange<Double>) -> CMTimeRange {
        CMTimeRange(start: time(range.lowerBound), end: time(range.upperBound))
    }

    /// `range` of the cleaned take (cleaned time), picture and sound, from the take's kept parts.
    static func composition(of asset: AVAsset, kept: [ClosedRange<Double>],
                            range: ClosedRange<Double>? = nil) async throws -> AVMutableComposition {
        let composition = AVMutableComposition()
        let wanted = range ?? 0...Cleanup.length(of: kept)
        let pieces = Cleanup.pieces(of: wanted, kept: kept)
        for type in [AVMediaType.video, .audio] {
            guard let source = try await asset.loadTracks(withMediaType: type).first,
                  let track = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            let available = try await source.load(.timeRange)
            for piece in pieces {
                // The sound can start a moment after the picture; only insert what's there.
                let wantedRange = timeRange(piece.source)
                let range = wantedRange.intersection(available)
                guard range.duration > .zero else { continue }
                try track.insertTimeRange(range, of: source, at: time(piece.at) + (range.start - wantedRange.start))
            }
            if type == .video { track.preferredTransform = try await source.load(.preferredTransform) }
        }
        return composition
    }
}
