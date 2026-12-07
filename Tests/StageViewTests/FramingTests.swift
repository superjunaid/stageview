import CoreVideo
import XCTest
@testable import StageView

final class FramingGeometryTests: XCTestCase {
    func testVideoRectLetterboxes() {
        // A 16:9 camera in a 4:3 preview: full width, bars top and bottom.
        let rect = FramingGeometry.videoRect(in: CGSize(width: 400, height: 300), videoSize: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(rect.width, 400, accuracy: 0.001)
        XCTAssertEqual(rect.height, 225, accuracy: 0.001)
        XCTAssertEqual(rect.minY, 37.5, accuracy: 0.001)
        // Unknown size: the whole preview.
        XCTAssertEqual(FramingGeometry.videoRect(in: CGSize(width: 400, height: 300), videoSize: nil),
                       CGRect(x: 0, y: 0, width: 400, height: 300))
    }

    func testThirdsGrid() {
        let rect = CGRect(x: 0, y: 0, width: 300, height: 150)
        let lines = FramingGeometry.lines(in: rect, grid: true, center: false)
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines.contains(.init(from: CGPoint(x: 100, y: 0), to: CGPoint(x: 100, y: 150))))
        XCTAssertTrue(lines.contains(.init(from: CGPoint(x: 200, y: 0), to: CGPoint(x: 200, y: 150))))
        XCTAssertTrue(lines.contains(.init(from: CGPoint(x: 0, y: 50), to: CGPoint(x: 300, y: 50))))
        XCTAssertTrue(lines.contains(.init(from: CGPoint(x: 0, y: 100), to: CGPoint(x: 300, y: 100))))
    }

    func testCenterLines() {
        let rect = CGRect(x: 10, y: 20, width: 200, height: 100)
        let lines = FramingGeometry.lines(in: rect, grid: false, center: true)
        XCTAssertEqual(lines.count, 2)
        XCTAssertEqual(lines[0], .init(from: CGPoint(x: 110, y: 20), to: CGPoint(x: 110, y: 120)), "full-height center line")
        XCTAssertEqual(lines[1].from.y, 70)
        XCTAssertEqual(lines[1].to.x - lines[1].from.x, 8, accuracy: 0.001, "crosshair bar is 8% of the short side")
        XCTAssertTrue(FramingGeometry.lines(in: rect, grid: false, center: false).isEmpty)
    }

    func testLineWidthScales() {
        XCTAssertEqual(FramingGeometry.lineWidth(for: CGRect(x: 0, y: 0, width: 320, height: 180)), 0.5)
        XCTAssertEqual(FramingGeometry.lineWidth(for: CGRect(x: 0, y: 0, width: 3840, height: 2160)), 3)
    }
}

final class CenteringHintTests: XCTestCase {
    func testHysteresis() {
        var state = CenteringHintState()
        XCTAssertEqual(state.update(faceCenterX: 0.5), .centered)
        XCTAssertEqual(state.update(faceCenterX: 0.54), .centered, "4% off: within tolerance")
        // Face right of center in the picture: the presenter is to their own left, so move right.
        XCTAssertEqual(state.update(faceCenterX: 0.56), .moveRight)
        XCTAssertEqual(state.update(faceCenterX: 0.54), .moveRight, "stays until clearly centered")
        XCTAssertEqual(state.update(faceCenterX: 0.535), .moveRight)
        XCTAssertEqual(state.update(faceCenterX: 0.52), .centered)
        XCTAssertEqual(state.update(faceCenterX: 0.44), .moveLeft)
        XCTAssertEqual(state.update(faceCenterX: 0.47), .moveLeft, "still beyond the 3% exit")
        XCTAssertEqual(state.update(faceCenterX: 0.6), .moveRight, "crosses straight over")
        XCTAssertEqual(state.update(faceCenterX: nil), .centered, "no face, no hint")
    }

    func testHintText() {
        XCTAssertNil(CenteringHint.centered.text)
        XCTAssertEqual(CenteringHint.moveLeft.text, "Move left a little")
    }
}

/// Guides are drawn by SwiftUI over the previews only: switching them on must not change a
/// single pixel of what the compositor hands to the display layers and the recorder.
final class FramingStaysOffProgramTests: XCTestCase {
    private func makeBuffer(width: Int = 64, height: Int = 36) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &buffer)
        let pixels = buffer!
        CVPixelBufferLockBaseAddress(pixels, [])
        let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
        for i in 0..<(CVPixelBufferGetBytesPerRow(pixels) * height) { base[i] = UInt8(i % 251) }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        return pixels
    }

    private func bytes(_ buffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let count = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
        return Array(UnsafeBufferPointer(start: CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self),
                                         count: count))
    }

    func testCompositorOutputUnaffectedByGuides() {
        let defaults = UserDefaults.standard
        let saved = ["framingGrid", "framingCenter", "framingCenteringHint"].map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }

        let compositor = ProgramCompositor()
        let camera = makeBuffer()
        let before = bytes(compositor.render(camera, frameDuration: 1.0 / 30))

        let guides = FramingGuides()
        guides.showGrid = true
        guides.showCenter = true
        guides.centeringHint = true
        let output = compositor.render(camera, frameDuration: 1.0 / 30)
        XCTAssertTrue(output === camera, "no graphics: the program is the camera frame itself")
        XCTAssertEqual(bytes(output), before)
        XCTAssertEqual(bytes(camera), before, "the camera frame (clean / ISO) is untouched")
    }
}
