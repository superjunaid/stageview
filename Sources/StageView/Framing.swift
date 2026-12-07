import AVFoundation
import SwiftUI
import Vision

// Framing guides for the camera previews: a rule-of-thirds grid, center lines, and an optional
// "move left a little" hint from on-device face detection. They are drawn by SwiftUI on top of
// the preview views only. Nothing here touches the ProgramCompositor, the program display
// layers or the Recorder, so guides never reach the program output, the backdrop or any file.

// MARK: - Geometry

enum FramingGeometry {
    struct Line: Equatable {
        var from: CGPoint
        var to: CGPoint
    }

    /// Where an aspect-fit video of `videoSize` sits inside `container` (as the preview layers draw it).
    static func videoRect(in container: CGSize, videoSize: CGSize?) -> CGRect {
        guard let videoSize, videoSize.width > 0, videoSize.height > 0, container.width > 0, container.height > 0
        else { return CGRect(origin: .zero, size: container) }
        let scale = min(container.width / videoSize.width, container.height / videoSize.height)
        let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// The lines to draw inside `rect`.
    static func lines(in rect: CGRect, grid: Bool, center: Bool) -> [Line] {
        var lines: [Line] = []
        if grid {
            for third in [1.0 / 3, 2.0 / 3] {
                let x = rect.minX + rect.width * third, y = rect.minY + rect.height * third
                lines.append(Line(from: CGPoint(x: x, y: rect.minY), to: CGPoint(x: x, y: rect.maxY)))
                lines.append(Line(from: CGPoint(x: rect.minX, y: y), to: CGPoint(x: rect.maxX, y: y)))
            }
        }
        if center {
            let mid = CGPoint(x: rect.midX, y: rect.midY)
            let arm = min(rect.width, rect.height) * 0.04
            // The full-height vertical center line, plus a short crosshair bar at the middle.
            lines.append(Line(from: CGPoint(x: mid.x, y: rect.minY), to: CGPoint(x: mid.x, y: rect.maxY)))
            lines.append(Line(from: CGPoint(x: mid.x - arm, y: mid.y), to: CGPoint(x: mid.x + arm, y: mid.y)))
        }
        return lines
    }

    /// Thin at small previews, a little thicker on a big prompter screen.
    static func lineWidth(for rect: CGRect) -> CGFloat {
        max(0.5, min(rect.width, rect.height) / 720)
    }
}

// MARK: - Centering hint

/// Which way the presenter should move to be centered, from the presenter's own point of view.
enum CenteringHint: Equatable {
    case centered, moveLeft, moveRight

    var text: String? {
        switch self {
        case .centered: return nil
        case .moveLeft: return "Move left a little"
        case .moveRight: return "Move right a little"
        }
    }
}

/// Turns face positions into a steady hint: it appears beyond `enter` (5% of the width off
/// center) and only goes away inside `exit` (3%), so standing near the edge doesn't flicker.
struct CenteringHintState {
    var enter = 0.05
    var exit = 0.03
    private(set) var hint = CenteringHint.centered

    init(enter: Double = 0.05, exit: Double = 0.03) {
        self.enter = enter
        self.exit = exit
    }

    /// `faceCenterX` is 0…1 across the camera picture as recorded (not mirrored); nil is no face.
    mutating func update(faceCenterX: Double?) -> CenteringHint {
        guard let x = faceCenterX else {
            hint = .centered
            return hint
        }
        let offset = x - 0.5
        // The camera faces the presenter: a face right of center in the picture is the
        // presenter standing to their own left, so they should move to their right.
        let wanted: CenteringHint = offset > 0 ? .moveRight : .moveLeft
        switch hint {
        case .centered:
            if abs(offset) > enter { hint = wanted }
        case .moveLeft, .moveRight:
            if abs(offset) < exit {
                hint = .centered
            } else if wanted != hint, abs(offset) > enter {
                hint = wanted
            }
        }
        return hint
    }
}

// MARK: - Settings and face tracking

/// The framing guide switches (remembered across launches) and the face position for the hint.
final class FramingGuides: ObservableObject {
    @Published var showGrid = UserDefaults.standard.bool(forKey: "framingGrid") {
        didSet { UserDefaults.standard.set(showGrid, forKey: "framingGrid") }
    }
    @Published var showCenter = UserDefaults.standard.bool(forKey: "framingCenter") {
        didSet { UserDefaults.standard.set(showCenter, forKey: "framingCenter") }
    }
    /// Off by default: runs face detection on this Mac a few times a second.
    @Published var centeringHint = UserDefaults.standard.bool(forKey: "framingCenteringHint") {
        didSet {
            UserDefaults.standard.set(centeringHint, forKey: "framingCenteringHint")
            detector.enabled = centeringHint
            if !centeringHint { faceCenter = nil; hint = .centered; state = CenteringHintState() }
        }
    }
    /// The face's center, 0…1 across and down the camera picture (top-left origin), or nil.
    @Published private(set) var faceCenter: CGPoint?
    @Published private(set) var hint = CenteringHint.centered

    let detector = FaceCenterDetector()
    private var state = CenteringHintState()

    init() {
        detector.enabled = centeringHint
        detector.onResult = { [weak self] center in
            DispatchQueue.main.async { self?.receive(center) }
        }
    }

    private func receive(_ center: CGPoint?) {
        guard centeringHint else { return }
        if faceCenter != center { faceCenter = center }
        let next = state.update(faceCenterX: center.map { Double($0.x) })
        if hint != next { hint = next }
    }
}

/// Finds the main face in camera frames, at most three times a second, on its own queue so
/// the capture queue never waits for it. On-device Vision only; frames aren't kept.
final class FaceCenterDetector: @unchecked Sendable {
    var onResult: ((CGPoint?) -> Void)?
    private let lock = NSLock()
    private var _enabled = false
    private var busy = false
    private var lastRun = 0.0
    private let queue = DispatchQueue(label: "framing.faces", qos: .utility)
    private let interval = 1.0 / 3

    var enabled: Bool {
        get { lock.withLock { _enabled } }
        set { lock.withLock { _enabled = newValue } }
    }

    /// Called on the capture queue with the untouched camera frame.
    func consider(_ buffer: CVPixelBuffer, now: Double) {
        let go = lock.withLock { () -> Bool in
            guard _enabled, !busy, now - lastRun >= interval else { return false }
            busy = true
            lastRun = now
            return true
        }
        guard go else { return }
        let box = PixelBufferBox(buffer: buffer)
        queue.async { [weak self] in
            guard let self else { return }
            let center = Self.faceCenter(in: box.buffer)
            lock.withLock { self.busy = false }
            if enabled { onResult?(center) }
        }
    }

    /// The center of the largest face, in 0…1 with a top-left origin.
    static func faceCenter(in buffer: CVPixelBuffer) -> CGPoint? {
        let request = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: buffer, orientation: .up)
        guard (try? handler.perform([request])) != nil,
              let face = request.results?.max(by: { $0.boundingBox.width * $0.boundingBox.height
                                                    < $1.boundingBox.width * $1.boundingBox.height }) else { return nil }
        let box = face.boundingBox  // Vision: normalized, bottom-left origin
        return CGPoint(x: box.midX, y: 1 - box.midY)
    }
}

/// Pixel buffers aren't Sendable; this one is only read after being handed over.
private struct PixelBufferBox: @unchecked Sendable {
    let buffer: CVPixelBuffer
}

// MARK: - Overlay

/// The guides over a camera preview. `mirrored` matches the preview's own mirroring so the face
/// marker sits on the face; `showsHint` puts the "move left" words up (the presenter's screen).
struct FramingOverlay: View {
    @ObservedObject var guides: FramingGuides
    @ObservedObject var signal: CameraSignalInfo
    var mirrored = false
    /// The prompter's glass flip: the words are flipped so they read right in the glass.
    var flipped = false
    var showsHint = false

    var body: some View {
        GeometryReader { geo in
            let rect = FramingGeometry.videoRect(in: geo.size, videoSize: signal.received ?? signal.activeSize)
            let width = FramingGeometry.lineWidth(for: rect)
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    var path = Path()
                    for line in FramingGeometry.lines(in: rect, grid: guides.showGrid, center: guides.showCenter) {
                        path.move(to: line.from)
                        path.addLine(to: line.to)
                    }
                    // A soft dark edge under a faint white line: visible on bright and dark scenes.
                    context.stroke(path, with: .color(.black.opacity(0.3)), lineWidth: width * 2.5)
                    context.stroke(path, with: .color(.white.opacity(0.5)), lineWidth: width)
                }
                if guides.centeringHint, let face = guides.faceCenter {
                    let x = rect.minX + rect.width * (mirrored ? 1 - face.x : face.x)
                    let y = rect.minY + rect.height * face.y
                    let size = max(8, rect.width * 0.025)
                    Circle()
                        .strokeBorder(.white.opacity(0.7), lineWidth: max(1, width * 1.5))
                        .background(Circle().fill(.black.opacity(0.15)))
                        .frame(width: size, height: size)
                        .position(x: x, y: y)
                    if showsHint, let text = guides.hint.text {
                        let left = guides.hint == .moveLeft
                        // As the presenter sees it (through the glass, if flipped): on a mirrored
                        // self-view their left is on the left, as in a mirror.
                        let seenMirrored = mirrored != flipped
                        let pointsLeft = seenMirrored ? left : !left
                        Label(text, systemImage: pointsLeft ? "arrow.left" : "arrow.right")
                            .labelStyle(.titleAndIcon)
                            .font(.system(size: max(11, rect.height * 0.05), weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(.horizontal, rect.height * 0.03)
                            .padding(.vertical, rect.height * 0.012)
                            .background(.black.opacity(0.45), in: Capsule())
                            .scaleEffect(x: flipped ? -1 : 1, y: 1)
                            .position(x: rect.midX, y: rect.maxY - rect.height * 0.1)
                    }
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// The three framing switches, for the gear menus on the camera previews.
struct FramingMenuItems: View {
    @ObservedObject var guides: FramingGuides

    var body: some View {
        Toggle("Grid (Thirds)", isOn: $guides.showGrid)
        Toggle("Center Lines", isOn: $guides.showCenter)
        Toggle("Centering Hint (Face)", isOn: $guides.centeringHint)
    }
}
