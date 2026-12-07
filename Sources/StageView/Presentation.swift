import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// A slide deck for the prompter: the slides come from a PDF, the speaker notes from the
/// PowerPoint file of the same name beside it (if there is one), read straight out of the .pptx.
/// Keynote files go through Keynote first (KeynoteDeck), which gives a PDF and the notes.
final class Presentation {
    let title: String
    let notes: [String]
    /// Nil when only a PowerPoint file was found: notes, but no slide pictures.
    private let document: PDFDocument?
    private var cache: [Int: NSImage] = [:]
    private var thumbnails: [Int: NSImage] = [:]

    var count: Int { document?.pageCount ?? notes.count }
    var hasSlides: Bool { document != nil }

    static let fileTypes = ["pdf", "pptx", "key"]

    /// Slides from a PDF with notes from elsewhere (a Keynote export).
    init?(title: String, pdf: URL, notes: [String]) {
        guard let document = PDFDocument(url: pdf), document.pageCount > 0 else { return nil }
        self.title = title
        self.document = document
        self.notes = (0..<document.pageCount).map { $0 < notes.count ? notes[$0] : "" }
    }

    /// Opens a PDF or a PowerPoint file, pairing it with its namesake (deck.pdf + deck.pptx).
    init?(url: URL) {
        let base = url.deletingPathExtension()
        let pdf = url.pathExtension.lowercased() == "pdf" ? url : Self.sibling(of: base, extension: "pdf")
        let pptx = url.pathExtension.lowercased() == "pptx" ? url : Self.sibling(of: base, extension: "pptx")
        let document = pdf.flatMap(PDFDocument.init(url:))
        let notes = pptx.map(Self.speakerNotes(in:)) ?? []
        guard (document?.pageCount ?? 0) > 0 || !notes.isEmpty else { return nil }
        self.document = document
        self.title = base.lastPathComponent
        let slides = document?.pageCount ?? notes.count
        self.notes = (0..<slides).map { $0 < notes.count ? notes[$0] : "" }
    }

    func image(at index: Int) -> NSImage? {
        guard let document, let page = document.page(at: index) else { return nil }
        if let cached = cache[index] { return cached }
        let bounds = page.bounds(for: .mediaBox)
        let width: CGFloat = 1600
        let image = page.thumbnail(of: NSSize(width: width, height: width * bounds.height / max(bounds.width, 1)),
                                   for: .mediaBox)
        cache[index] = image
        return image
    }

    /// A small picture for the slide list.
    func thumbnail(at index: Int) -> NSImage? {
        guard let document, let page = document.page(at: index) else { return nil }
        if let cached = thumbnails[index] { return cached }
        let image = page.thumbnail(of: NSSize(width: 320, height: 320), for: .mediaBox)
        thumbnails[index] = image
        return image
    }

    static func sibling(of base: URL, extension ext: String) -> URL? {
        let folder = base.deletingLastPathComponent()
        let name = base.lastPathComponent.lowercased()
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.pathExtension.lowercased() == ext && $0.deletingPathExtension().lastPathComponent.lowercased() == name }
    }

    // MARK: PowerPoint notes

    /// Speaker notes per slide, in slide order. A .pptx is a zip of XML files: the slide order
    /// is in ppt/presentation.xml, each slide's notes page is linked from its .rels file, and
    /// the notes are the text runs (<a:t>) of that page, one paragraph per <a:p>.
    static func speakerNotes(in pptx: URL) -> [String] {
        func read(_ path: String) -> String? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            process.arguments = ["-p", pptx.path, path]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = Pipe()
            guard (try? process.run()) != nil else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
        }
        func targets(in rels: String) -> [String: (target: String, type: String)] {
            var result: [String: (String, String)] = [:]
            for tag in matches(#"<Relationship\b[^>]*>"#, in: rels) {
                guard let id = attribute("Id", in: tag), let target = attribute("Target", in: tag) else { continue }
                result[id] = (target, attribute("Type", in: tag) ?? "")
            }
            return result
        }

        guard let presentation = read("ppt/presentation.xml"),
              let presentationRels = read("ppt/_rels/presentation.xml.rels") else { return [] }
        let slideTargets = targets(in: presentationRels)
        let order = matches(#"<p:sldId\b[^>]*>"#, in: presentation).compactMap { attribute("r:id", in: $0) }

        return order.map { relationship -> String in
            guard let slide = slideTargets[relationship]?.target else { return "" }
            let slideName = (slide as NSString).lastPathComponent
            let slideFolder = "ppt/" + (slide as NSString).deletingLastPathComponent
            guard let rels = read("\(slideFolder)/_rels/\(slideName).rels"),
                  let notesTarget = targets(in: rels).values.first(where: { $0.type.hasSuffix("/notesSlide") })?.target,
                  let notesXML = read(resolve(notesTarget, from: slideFolder)) else { return "" }
            return notesText(notesXML)
        }
    }

    /// The text of a notes page, skipping the slide-number placeholder.
    private static func notesText(_ xml: String) -> String {
        let shapes = matches(#"<p:sp>[\s\S]*?</p:sp>"#, in: xml)
        let paragraphs = shapes
            .filter { !$0.contains("type=\"sldNum\"") && !$0.contains("type=\"sldImg\"") }
            .flatMap { shape in
                matches(#"<a:p>[\s\S]*?</a:p>|<a:p\b[^>]*>[\s\S]*?</a:p>"#, in: shape).map { paragraph in
                    // A line break inside a paragraph (Shift-Return) becomes a newline.
                    matches(#"<a:t>[\s\S]*?</a:t>"#, in: paragraph.replacingOccurrences(of: "<a:br/>", with: "<a:t>\n</a:t>"))
                        .map { decode(String($0.dropFirst(5).dropLast(6))) }
                        .joined()
                }
            }
        return paragraphs.map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func resolve(_ target: String, from folder: String) -> String {
        var parts = folder.split(separator: "/").map(String.init)
        for piece in target.split(separator: "/").map(String.init) {
            if piece == ".." { _ = parts.popLast() } else if piece != "." { parts.append(piece) }
        }
        return parts.joined(separator: "/")
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { Range($0.range, in: text).map { String(text[$0]) } }
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        guard let match = matches(#"\b\#(escaped)="[^"]*""#, in: tag).first,
              let start = match.firstIndex(of: "\"") else { return nil }
        return decode(String(match[match.index(after: start)...].dropLast()))
    }

    private static func decode(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}

/// The prompter while presenting: the current slide large, the notes beside it in big text,
/// the next slide below the notes, and where you are in the deck. Sizes follow the view, so
/// the small monitor in the control window matches the prompter.
struct PresentationPrompterView: View {
    let presentation: Presentation
    let slide: Int
    var textScale: Double = 1
    /// Space to leave at the top right for the self-view.
    var reserveTopRight: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let index = min(max(slide, 0), max(presentation.count - 1, 0))
            HStack(alignment: .top, spacing: w * 0.025) {
                VStack(alignment: .leading, spacing: h * 0.02) {
                    Color.clear.frame(height: h * 0.08)  // room for the REC timer and clock
                    slideImage(index, emptyText: "No slide picture. Save a PDF of the deck beside the PowerPoint file.")
                        .frame(maxWidth: .infinity, maxHeight: h * 0.7, alignment: .topLeading)
                    Text("Slide \(index + 1) of \(presentation.count)")
                        .font(.system(size: h * 0.04, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                }
                .frame(width: w * 0.58)

                VStack(alignment: .leading, spacing: h * 0.02) {
                    Color.clear.frame(height: reserveTopRight)
                    Text("NOTES")
                        .font(.system(size: h * 0.028, weight: .bold))
                        .foregroundStyle(.cyan.opacity(0.8))
                    // Long notes shrink to fit rather than scroll: nobody can scroll a prompter hands-free.
                    let notes = presentation.notes[index]
                    let rtl = PrompterScript.isRightToLeft(notes)
                    Text(notes.isEmpty ? "No notes for this slide." : notes)
                        .font(.system(size: h * 0.05 * textScale, weight: .medium))
                        .minimumScaleFactor(0.35)
                        .multilineTextAlignment(rtl ? .trailing : .leading)
                        .foregroundStyle(notes.isEmpty ? .white.opacity(0.4) : .white)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: rtl ? .topTrailing : .topLeading)
                    if index + 1 < presentation.count {
                        HStack(alignment: .bottom, spacing: w * 0.01) {
                            Text("NEXT")
                                .font(.system(size: h * 0.025, weight: .bold))
                                .foregroundStyle(.white.opacity(0.5))
                            slideImage(index + 1, emptyText: "")
                                .frame(height: h * 0.16)
                        }
                    }
                }
            }
            .padding(h * 0.04)
            .frame(width: w, height: h, alignment: .topLeading)
        }
        .background(Color.black)
    }

    @ViewBuilder
    private func slideImage(_ index: Int, emptyText: String) -> some View {
        if let image = presentation.image(at: index) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else if !emptyText.isEmpty {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.08))
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay { Text(emptyText).foregroundStyle(.white.opacity(0.5)).multilineTextAlignment(.center).padding() }
        }
    }
}

/// The Slides tab: open a deck, jump to any slide, and open the window to share in Zoom.
struct SlidesPanel: View {
    @EnvironmentObject var show: ShowController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.on.rectangle")
                Text(show.presentation?.title ?? "No deck open").lineLimit(1).truncationMode(.middle)
                if let deck = show.presentation { Text("\(deck.count)").foregroundStyle(.secondary) }
                Spacer()
                Menu {
                    Button("Open Keynote, PowerPoint or PDF…") { show.importingDeck = true }
                    if !show.recentDecks.isEmpty {
                        Section("Recent") {
                            ForEach(show.recentDecks, id: \.self) { url in
                                Button(url.lastPathComponent) { open(url) }
                            }
                        }
                    }
                    Divider()
                    Button("Slides Window") { openWindow(id: "slides") }
                        .disabled(show.presentation == nil)
                    Button("Close Deck") { show.closePresentation() }
                        .disabled(show.presentation == nil)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            Divider()

            if let loading = show.deckLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Opening \(loading) in Keynote\u{2026}").font(.callout)
                    Text("The first time takes a few seconds. After that it opens straight away.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let deck = show.presentation {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 12) {
                            ForEach(0..<deck.count, id: \.self) { index in
                                SlideTile(deck: deck, index: index, current: index == show.slide)
                                    .id(index)
                                    .onTapGesture { show.goToSlide(index) }
                            }
                        }
                        .padding(14)
                    }
                    .onChange(of: show.slide) { _, slide in
                        withAnimation { proxy.scrollTo(slide, anchor: .center) }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No Slides", systemImage: "rectangle.on.rectangle")
                } description: {
                    Text("Open a Keynote file, a PowerPoint file or a PDF. Speaker notes show on the prompter beside each slide. The arrow keys and a clicker change slides.")
                } actions: {
                    Button("Open Keynote, PowerPoint or PDF…") { show.importingDeck = true }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .fileImporter(isPresented: $show.importingDeck,
                      allowedContentTypes: Presentation.fileTypes.compactMap { UTType(filenameExtension: $0) }) { result in
            if case .success(let url) = result { open(url) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: { Presentation.fileTypes.contains($0.pathExtension.lowercased()) }) else { return false }
            open(url)
            return true
        }
        .alert("Couldn\u{2019}t open the deck", isPresented: Binding(get: { show.deckError != nil }, set: {
            if !$0 { show.deckError = nil; show.deckErrorNeedsKeynote = false }
        })) {
            if show.deckErrorNeedsKeynote {
                Button("Get Keynote") { NSWorkspace.shared.open(KeynoteDeck.appStoreURL) }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK") {}
            }
        } message: {
            Text(show.deckError ?? "")
        }
    }

    private func open(_ url: URL) {
        show.openPresentation(url)
    }
}

private struct SlideTile: View {
    let deck: Presentation
    let index: Int
    let current: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Color.black
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if let image = deck.thumbnail(at: index) {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Text(deck.notes[index]).font(.caption2).foregroundStyle(.secondary).padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(current ? Color.accentColor : .clear, lineWidth: 3))
            HStack(spacing: 4) {
                Text("\(index + 1)").font(.caption.weight(.semibold)).monospacedDigit()
                if !deck.notes[index].isEmpty { Image(systemName: "text.alignleft").font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .contentShape(Rectangle())
    }
}

/// Just the current slide, filling its own window, for sharing in Zoom (Share Screen, then the
/// StageView Slides window). Slides change here as you move through the deck in StageView.
struct SlidesWindowView: View {
    @EnvironmentObject var show: ShowController

    var body: some View {
        ZStack {
            Color.black
            if let deck = show.presentation, let image = deck.image(at: show.slide) {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            } else {
                Text(show.presentation == nil ? "No deck open" : "No picture for this slide")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minWidth: 480, minHeight: 270)
    }
}
