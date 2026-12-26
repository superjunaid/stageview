import Foundation

/// One recording on its way to a PodGlue episode. Saved after every step, so a send that's cut
/// short (quit, crash, network gone) carries on from the parts already uploaded.
struct PodGlueUploadJob: Codable, Identifiable, Equatable {
    var id = UUID()
    let file: URL
    let episodeID: String
    let episodeTitle: String
    let size: Int64
    let durationSeconds: Int
    var kind = "video"
    var uploadID: String?
    var partSize: Int?
    /// ETag of each uploaded part, by part number.
    var etags: [Int: String] = [:]
    var mediaURL: String?
    /// The take is attached to the episode: nothing left to do.
    var attached = false
    /// The episode's stage after attaching.
    var stage: String?
    /// What PodGlue said about the transcript when the take was attached.
    var transcription: String?
    var transcriptionReason: String?
    /// The take's id in PodGlue, and what happened to it (`video_attached`, `video_kept`…).
    var takeID: String?
    var outcome: String?
    /// "Last take: move to Post-Prod" was ticked at Send.
    var moveToPostProd: Bool?
    /// How that went, in words, once it's done.
    var stageNote: String?
    /// A finished cut ("Send finished"), its shape in PodGlue's words, and the captions beside it.
    var finished: Bool?
    var variant: String?
    var captionsFile: URL?
    /// Why it went without captions, if it did.
    var captionsNote: String?
    /// When a finished cut's file was last written: finishing again writes the same file, and
    /// parts of the old one mustn't be joined with parts of the new.
    var fileModified: Date?

    /// What to tell the host once it's sent.
    var sentMessage: String {
        if let captionsNote { return "Sent. \(captionsNote)" }
        guard transcription == "not_queued" || transcription == "failed" else { return "Sent." }
        switch transcriptionReason {
        case "not_owner": return "Sent. The show owner can start the transcript in PodGlue."
        case "budget": return "Sent. Transcript not started: out of transcription credit."
        default: return "Sent. The transcript didn't start. You can start it in PodGlue."
        }
    }

    var partCount: Int? {
        guard let partSize, partSize > 0 else { return nil }
        return max(1, Int((size + Int64(partSize) - 1) / Int64(partSize)))
    }

    /// Part numbers still to upload.
    var missingParts: [Int] {
        guard let partCount else { return [] }
        return (1...partCount).filter { etags[$0] == nil }
    }

    func range(ofPart number: Int) -> (offset: Int64, length: Int) {
        let partSize = Int64(self.partSize ?? 0)
        let offset = Int64(number - 1) * partSize
        return (offset, Int(min(partSize, size - offset)))
    }

    var uploadedBytes: Int64 {
        etags.keys.reduce(0) { $0 + Int64(range(ofPart: $1).length) }
    }

    /// `[{ number, etag }]` in part order, for `POST /v1/uploads/{id}/complete`.
    var completedParts: [PodGlueUploadedPart] {
        etags.sorted { $0.key < $1.key }.map { PodGlueUploadedPart(number: $0.key, etag: $0.value) }
    }

    var fraction: Double { size > 0 ? min(Double(uploadedBytes) / Double(size), 1) : 0 }
}

/// Unfinished sends, kept in Application Support/StageView/podglue-uploads.json.
final class PodGlueUploadStore {
    let url: URL
    /// Sends save from their own tasks while the app reads the list.
    private let lock = NSLock()

    init(url: URL = PodGlueUploadStore.defaultURL) { self.url = url }

    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StageView", isDirectory: true)
            .appendingPathComponent("podglue-uploads.json")
    }

    func load() -> [PodGlueUploadJob] {
        lock.withLock { read() }
    }

    func save(_ job: PodGlueUploadJob) {
        lock.withLock {
            var jobs = read()
            if let index = jobs.firstIndex(where: { $0.id == job.id }) { jobs[index] = job } else { jobs.append(job) }
            write(jobs)
        }
    }

    func remove(_ id: PodGlueUploadJob.ID) { lock.withLock { write(read().filter { $0.id != id }) } }

    func removeAll() { lock.withLock { try? FileManager.default.removeItem(at: url) } }

    private func read() -> [PodGlueUploadJob] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([PodGlueUploadJob].self, from: data)) ?? []
    }

    private func write(_ jobs: [PodGlueUploadJob]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if jobs.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try? encoder.encode(jobs).write(to: url, options: .atomic)
        }
    }
}

/// Sends a job: creates the upload (or finds the parts already there), uploads the missing parts
/// three at a time with retries, completes it, attaches the take, and makes sure the episode is
/// at least In Studio.
final class PodGlueUploader {
    let api: PodGlueAPI
    /// For the part uploads to storage (signed URLs, no PodGlue sign-in on them).
    let storage: URLSession
    var parallelParts = 3
    var attempts = 4
    /// Seconds to wait before retry number `n` (1, 2, 4…).
    var backoff: (Int) -> TimeInterval = { pow(2, Double($0 - 1)) }

    init(api: PodGlueAPI, storage: URLSession = .shared) {
        self.api = api
        self.storage = storage
    }

    enum Failure: LocalizedError, Equatable {
        case fileMissing
        case emptyFile
        case partRefused(number: Int, status: Int)
        case noETag(number: Int)

        var errorDescription: String? {
            switch self {
            case .fileMissing: "The recording isn't where it was saved any more."
            case .emptyFile: "The recording is empty."
            case .partRefused(let number, let status): "Part \(number) wasn't accepted (error \(status))."
            case .noETag(let number): "Part \(number) uploaded, but storage didn't confirm it."
            }
        }
    }

    func send(_ start: PodGlueUploadJob,
              save: @escaping (PodGlueUploadJob) -> Void,
              progress: @escaping (Double) -> Void) async throws -> PodGlueUploadJob {
        var job = start
        guard FileManager.default.fileExists(atPath: job.file.path) else { throw Failure.fileMissing }
        guard job.size > 0 else { throw Failure.emptyFile }

        if job.mediaURL == nil {
            try await prepare(&job)
            save(job)
            progress(job.fraction)
            try await uploadMissingParts(&job, save: save, progress: progress)
            do {
                job.mediaURL = try await api.completeUpload(job.uploadID!, parts: job.completedParts)
            } catch let error as PodGlueError where error.code == "upload_incomplete" {
                // Storage is missing a part StageView thought it had: ask again and fill the gap once.
                try await prepare(&job)
                save(job)
                try await uploadMissingParts(&job, save: save, progress: progress)
                job.mediaURL = try await api.completeUpload(job.uploadID!, parts: job.completedParts)
            }
            save(job)
        }
        progress(1)

        if !job.attached {
            let captions = job.finished == true ? FinishedCaptions.read(job.captionsFile) : FinishedCaptions.Reading()
            let attached = try await api.attachTake(episode: job.episodeID, upload: job.uploadID!, kind: job.kind,
                                                    durationSeconds: job.durationSeconds, finished: job.finished == true,
                                                    variant: job.variant, captions: captions.text)
            job.captionsNote = captions.note
            job.attached = true
            job.stage = attached.stage
            job.transcription = attached.transcription
            job.transcriptionReason = attached.transcriptionReason
            job.takeID = attached.take?.id
            job.outcome = attached.outcome
            save(job)
        }
        // Attaching moves Idea and Pre-Production episodes to In Studio on PodGlue's side.
        // If it didn't (an older server), move it here; never move an episode backwards.
        if let stage = job.stage.flatMap(PodGlueStage.init(rawValue:)), stage.order < PodGlueStage.recorded.order {
            job.stage = try await api.setStage(episode: job.episodeID, to: .recorded)
            save(job)
        }
        if job.moveToPostProd == true, job.stageNote == nil {
            try await moveToPostProd(&job)
            save(job)
        }
        return job
    }

    /// The last take is in: on to Post-Prod, unless the episode is already there or further on.
    /// The stage is read again first, because a send can finish long after it was attached. The
    /// take is sent whatever happens here, so a refusal is told, not thrown.
    private func moveToPostProd(_ job: inout PodGlueUploadJob) async throws {
        let target = PodGlueStage.editing
        do {
            let now = try await api.episode(job.episodeID).stage
            job.stage = now
            guard let stage = PodGlueStage(rawValue: now), stage.order < target.order else {
                job.stageNote = "The episode is already in \(PodGlueStage.label(for: now)), so it stayed there."
                return
            }
            job.stage = try await api.setStage(episode: job.episodeID, to: target)
            job.stageNote = "Moved to \(target.label)."
        } catch {
            if Task.isCancelled { throw CancellationError() }
            job.stageNote = "It couldn't be moved to \(target.label): \(error.localizedDescription)"
        }
    }

    /// A new upload, or the parts the server already has for an earlier one.
    private func prepare(_ job: inout PodGlueUploadJob) async throws {
        if let uploadID = job.uploadID {
            do {
                let done = try await api.listParts(upload: uploadID)
                job.etags = Dictionary(done.map { ($0.number, $0.etag) }, uniquingKeysWith: { _, last in last })
                return
            } catch let error as PodGlueError where error.status == 404 {
                // The upload expired on the server: start over.
                job.uploadID = nil
                job.partSize = nil
                job.etags = [:]
            }
        }
        let created = try await api.createUpload(episode: job.episodeID, filename: job.file.lastPathComponent,
                                                 size: job.size, kind: job.kind)
        job.uploadID = created.uploadId
        job.partSize = created.partSize
        job.etags = [:]
    }

    private func uploadMissingParts(_ job: inout PodGlueUploadJob,
                                    save: @escaping (PodGlueUploadJob) -> Void,
                                    progress: @escaping (Double) -> Void) async throws {
        var queue = job.missingParts[...]
        let snapshot = job
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            func addNext() {
                guard let number = queue.popFirst() else { return }
                group.addTask { (number, try await self.uploadPart(number, of: snapshot)) }
            }
            for _ in 0..<parallelParts { addNext() }
            while let (number, etag) = try await group.next() {
                job.etags[number] = etag
                save(job)
                progress(job.fraction)
                addNext()
            }
        }
    }

    private func uploadPart(_ number: Int, of job: PodGlueUploadJob) async throws -> String {
        let (offset, length) = job.range(ofPart: number)
        let data = try Self.read(job.file, offset: offset, length: length)
        var url: URL?
        var attempt = 0
        while true {
            attempt += 1
            do {
                if url == nil {
                    url = try await api.signParts(upload: job.uploadID!, numbers: [number]).first { $0.number == number }?.url
                    guard url != nil else { throw PodGlueError.badResponse("no link for part \(number)") }
                }
                var request = URLRequest(url: url!)
                request.httpMethod = "PUT"
                let (_, response) = try await storage.upload(for: request, from: data)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200..<300).contains(status) {
                    guard let etag = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"), !etag.isEmpty else {
                        throw Failure.noETag(number: number)
                    }
                    return etag
                }
                // An expired or refused link gets signed again on the next try.
                url = nil
                throw Failure.partRefused(number: number, status: status)
            } catch let error as PodGlueError where !Self.isRetryable(error) {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt >= attempts { throw error }
                try await Task.sleep(nanoseconds: UInt64(backoff(attempt) * 1_000_000_000))
            }
        }
    }

    /// PodGlue errors worth trying again: its own hiccups and rate limits, not refusals.
    static func isRetryable(_ error: PodGlueError) -> Bool {
        guard let status = error.status else { return false }
        return status >= 500 || status == 408 || status == 429
    }

    static func read(_ file: URL, offset: Int64, length: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: length) ?? Data()
    }
}
