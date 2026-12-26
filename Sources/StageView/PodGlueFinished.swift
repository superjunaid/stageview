import AVFoundation
import SwiftUI

// "Send finished to PodGlue": a take's finished video and its vertical version, sent as finished
// cuts with their captions. PodGlue only lists them; the raw take is sent on its own.

/// The .srt next to a finished video, if PodGlue can take it.
enum FinishedCaptions {
    struct Reading: Equatable {
        var text: String?
        /// Why there are none, for the person.
        var note: String?
    }

    static let maxBytes = 512 * 1024

    static func read(_ file: URL?) -> Reading {
        guard let file, let data = try? Data(contentsOf: file), let text = String(data: data, encoding: .utf8),
              text.range(of: #"\d+:\d{2}(:\d{2})?[,.]\d{3}\s+-->\s+\d+:\d{2}(:\d{2})?[,.]\d{3}"#, options: .regularExpression) != nil,
              !text.contains("\0") else {
            return Reading(note: "It went without captions: there are none next to the finished video.")
        }
        guard data.count <= maxBytes else {
            return Reading(note: "It went without captions: they're over 512 KB, more than PodGlue takes.")
        }
        return Reading(text: text)
    }
}

extension PodGlueStudio {
    /// Where sending a take's finished files has got to, taken together.
    enum FinishedSend: Equatable {
        /// Nothing to send: no finished file, or not a PodGlue episode's take.
        case unavailable
        case ready
        case sending(Double)
        case sent(String)
        case failed(String)
    }

    /// The episode a script id belongs to ("podglue:episode:<id>").
    static func episodeID(fromScript id: String) -> String? {
        let prefix = scriptID("")
        return id.hasPrefix(prefix) && id.count > prefix.count ? String(id.dropFirst(prefix.count)) : nil
    }

    static func modified(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    /// The finished files of a take that are there, with their shape in PodGlue's words.
    static func finishedFiles(_ take: ScriptLibrary.Take) -> [(file: URL, variant: String)] {
        [(take.finished, "horizontal"), (take.finishedVertical, "vertical")].compactMap { file, variant in
            file.flatMap { FileManager.default.fileExists(atPath: $0.path) ? ($0, variant) : nil }
        }
    }

    /// One finished file's send, unless the file was made again since.
    private func sendState(ofFinished file: URL) -> SendState? {
        guard case .sent = sends[file] else { return sends[file] }
        guard let sent = sentVersions[file], let now = Self.modified(file), abs(sent.timeIntervalSince(now)) < 0.01 else { return nil }
        return sends[file]
    }

    func finishedSend(_ take: ScriptLibrary.Take, script: String) -> FinishedSend {
        guard isSignedIn, Self.episodeID(fromScript: script) != nil else { return .unavailable }
        let files = Self.finishedFiles(take)
        guard !files.isEmpty else { return .unavailable }
        let states = files.map { sendState(ofFinished: $0.file) }
        var fractions = 0.0, sending = false, failure: String?, messages: [String] = []
        for state in states {
            switch state {
            case .sending(let fraction): sending = true; fractions += fraction
            case .sent(_, let message): fractions += 1; messages.append(message)
            case .failed(let reason): failure = failure ?? reason
            case nil: break
            }
        }
        if sending { return .sending(fractions / Double(files.count)) }
        if let failure { return .failed(failure) }
        guard messages.count == files.count else { return .ready }
        return .sent(messages.first { $0 != "Sent." } ?? "Sent.")
    }

    /// Sends the finished video and the vertical version (whichever are there and haven't been
    /// sent). Only ever called from a button.
    @MainActor @discardableResult
    func sendFinished(_ take: ScriptLibrary.Take, script: String) -> Task<Void, Never>? {
        guard isSignedIn, let episodeID = Self.episodeID(fromScript: script), let scripts,
              // Another take of the script being finished writes these same files.
              !scripts.takes(for: script).contains(where: { scripts.finishing[$0.id] == .working }) else { return nil }
        let title = scripts.fileTitle(for: script)
        let captions = take.finished?.deletingPathExtension().appendingPathExtension("srt")
        let files = Self.finishedFiles(take).filter { file, _ in
            switch sendState(ofFinished: file) {
            case .sending, .sent: false
            case .failed, nil: true
            }
        }
        // Marked first, so pressing twice, or finishing again meanwhile, can't get in between.
        for (file, _) in files { sends[file] = .sending(0) }
        return Task { @MainActor [weak self] in
            for (file, variant) in files {
                let seconds = (try? await AVURLAsset(url: file).load(.duration).seconds) ?? 0
                // Signed out meanwhile: the marks are gone too.
                guard let self, isSignedIn, isSending(file) else { return }
                if let job = uploadStore.load().first(where: { $0.file == file }) {
                    run(job)
                    continue
                }
                var job = PodGlueUploadJob(file: file, episodeID: episodeID, episodeTitle: title, size: Self.size(file),
                                           durationSeconds: seconds.isFinite ? Int(seconds.rounded()) : 0)
                job.finished = true
                job.variant = variant
                job.captionsFile = captions
                job.fileModified = Self.modified(file)
                uploadStore.save(job)
                run(job)
            }
        }
    }

    static func size(_ file: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// The job to carry on with: a finished cut that was made again since its send began starts
    /// over, so parts of two versions are never joined.
    static func current(_ job: PodGlueUploadJob) -> PodGlueUploadJob {
        guard job.finished == true, !job.attached, let began = job.fileModified, let now = modified(job.file),
              abs(began.timeIntervalSince(now)) >= 0.01 else { return job }
        var fresh = PodGlueUploadJob(id: job.id, file: job.file, episodeID: job.episodeID, episodeTitle: job.episodeTitle,
                                     size: size(job.file), durationSeconds: job.durationSeconds)
        fresh.finished = true
        fresh.variant = job.variant
        fresh.captionsFile = job.captionsFile
        fresh.fileModified = now
        return fresh
    }
}

/// Under a finished take of a PodGlue episode: send the finished files, and how that's going.
struct SendFinishedNote: View {
    @EnvironmentObject var podglue: PodGlueStudio
    @EnvironmentObject var scripts: ScriptLibrary
    let take: ScriptLibrary.Take
    let scriptID: String

    var body: some View {
        if scripts.finishing[take.id] == nil {
            content.font(.caption)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch podglue.finishedSend(take, script: scriptID) {
        case .unavailable:
            EmptyView()
        case .ready:
            Button("Send finished to PodGlue") { podglue.sendFinished(take, script: scriptID) }
                .buttonStyle(.link)
                .help(Self.help(PodGlueStudio.finishedFiles(take).count))
        case .sending(let fraction):
            Text("Sending finished \(Int(fraction * 100))%").monospacedDigit().foregroundStyle(.secondary)
        case .sent(let message):
            Text(message == "Sent." ? "Finished sent to PodGlue" : "Finished sent, without captions")
                .foregroundStyle(.secondary)
                .help(message == "Sent." ? "It's listed with the episode's takes, marked Finished" : message)
        case .failed(let reason):
            Button("Couldn't send finished. Try again") { podglue.sendFinished(take, script: scriptID) }
                .buttonStyle(.link)
                .tint(.orange)
                .help(reason)
        }
    }

    static func help(_ files: Int) -> String {
        "Uploads the finished video\(files > 1 ? " and its vertical version" : "") with captions, for editors to start from. "
            + "PodGlue lists \(files > 1 ? "them" : "it") apart from raw takes, and the episode's video stays as it is."
    }
}
