import CoreImage
import XCTest
@testable import StageView

final class BackdropDimmingTests: XCTestCase {
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])

    private func pixel(_ image: CIImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        context.render(image, toBitmap: &bytes, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: nil)
        return bytes
    }

    private let grey = CIImage(color: CIColor(red: 0.8, green: 0.6, blue: 0.4)).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))

    func testFullBrightnessLeavesThePictureUntouched() {
        let image = BackdropDimming.apply(grey, brightness: 1)
        XCTAssertTrue(image === grey, "no filter at 100%")
    }

    func testHalfBrightnessHalvesEveryChannelAndKeepsAlpha() {
        let before = pixel(grey), after = pixel(BackdropDimming.apply(grey, brightness: 0.5))
        for channel in 0..<3 {
            XCTAssertEqual(Double(after[channel]), Double(before[channel]) / 2, accuracy: 1.5)
        }
        XCTAssertEqual(after[3], 255)
    }

    func testValuesAreKeptInRange() {
        XCTAssertEqual(BackdropDimming.clamp(0), 0.2)
        XCTAssertEqual(BackdropDimming.clamp(1.4), 1)
        XCTAssertEqual(BackdropDimming.clamp(0.6), 0.6)
        // Even an out-of-range value never blacks the backdrop out completely.
        let dimmest = pixel(BackdropDimming.apply(grey, brightness: 0))
        XCTAssertGreaterThan(dimmest[0], 0)
    }

    func testVideoCompositionStartsAtFullBrightness() {
        XCTAssertEqual(VideoBlur().brightness, 1)
    }
}
