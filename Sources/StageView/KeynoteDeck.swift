import AppKit
import CryptoKit

/// Keynote files (.key) can't be read directly: the format is Apple's own and undocumented. So
/// StageView asks Keynote to export the slides as a PDF and hand over each slide's presenter
/// notes, then keeps both in a cache until the file changes. The same export gives slide
/// pictures for a PowerPoint file that has no PDF beside it.
enum KeynoteDeck {
    /// The newer Keynote (Keynote Creator Studio) first, then the classic one.
    static let bundleIDs = ["com.apple.Keynote", "com.apple.iWork.Keynote"]
    /// Keynote on the Mac App Store (free).
    static let appStoreURL = URL(string: "macappstore://apps.apple.com/app/id409183694")!

    /// The Keynote installed on this Mac, if any.
    static var bundleID: String? {
        bundleIDs.first { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
    }

    static var isInstalled: Bool { bundleID != nil }

    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    struct Export {
        let pdf: URL
        let notes: [String]
    }

    /// A previous export of this exact file, if it hasn't changed since.
    static func cached(_ source: URL) -> Export? {
        let folder = cacheFolder(for: source)
        let pdf = folder.appendingPathComponent("slides.pdf")
        guard FileManager.default.fileExists(atPath: pdf.path),
              let data = try? Data(contentsOf: folder.appendingPathComponent("notes.json")),
              let notes = try? JSONDecoder().decode([String].self, from: data) else { return nil }
        return Export(pdf: pdf, notes: notes)
    }

    static func export(_ source: URL) async throws -> Export {
        guard let bundleID else { throw Failure("Opening Keynote files needs Keynote, which is free on the App Store.") }
        let folder = cacheFolder(for: source)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pdf = folder.appendingPathComponent("slides.pdf")
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty

        let output = try await Task.detached { () -> String in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-", source.path, pdf.path, wasRunning ? "keep" : "quit"]
            let input = Pipe(), out = Pipe(), err = Pipe()
            process.standardInput = input
            process.standardOutput = out
            process.standardError = err
            try process.run()
            // Keynote's scripting words are looked up when the script compiles, so the app is named in it.
            input.fileHandleForWriting.write(Data(script.replacingOccurrences(of: "KEYNOTE_ID", with: bundleID).utf8))
            try input.fileHandleForWriting.close()
            // A big deck takes a while; give up rather than wait forever on a stuck Keynote.
            let deadline = DispatchWorkItem { process.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 300, execute: deadline)
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let errors = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            deadline.cancel()
            guard process.terminationStatus == 0 else {
                let message = String(decoding: errors, as: UTF8.self)
                if message.contains("-1743") || message.contains("Not authorized") {
                    throw Failure("StageView isn\u{2019}t allowed to use Keynote. Turn it on in System Settings \u{2192} Privacy & Security \u{2192} Automation \u{2192} StageView \u{2192} Keynote, then open the file again.")
                }
                throw Failure("Keynote couldn\u{2019}t export the slides. \(message.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
            return String(decoding: data, as: UTF8.self)
        }.value

        var text = output
        if text.hasSuffix("\n") { text.removeLast() }
        let notes = text.components(separatedBy: "\u{1E}").map {
            $0.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try JSONEncoder().encode(notes).write(to: folder.appendingPathComponent("notes.json"))
        return Export(pdf: pdf, notes: notes)
    }

    /// One folder per file and version (path, size and modification date).
    private static func cacheFolder(for source: URL) -> URL {
        let values = try? source.resourceValues(forKeys: [.contentModificationDateKey, .totalFileSizeKey, .fileSizeKey])
        let stamp = "\(source.resolvingSymlinksInPath().path)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values?.totalFileSize ?? values?.fileSize ?? 0)"
        let hash = SHA256.hash(data: Data(stamp.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StageView/Decks/\(hash)", isDirectory: true)
    }

    /// Exports the slides Keynote would show (skipped slides left out) and their presenter
    /// notes, separated by ASCII 30. Keynote quits afterwards unless it was already open.
    private static let script = #"""
    on run argv
        set sourcePath to item 1 of argv
        set pdfPath to item 2 of argv
        set quitAfter to (item 3 of argv) is "quit"
        tell application id "KEYNOTE_ID"
            set doc to open (POSIX file sourcePath)
            export doc to (POSIX file pdfPath) as PDF with properties {PDF image quality:Better, skipped slides:false}
            set notesList to {}
            repeat with s in slides of doc
                if skipped of s is false then set end of notesList to (presenter notes of s as text)
            end repeat
            close doc saving no
            if quitAfter then quit
        end tell
        set AppleScript's text item delimiters to (ASCII character 30)
        return notesList as text
    end run
    """#
}
