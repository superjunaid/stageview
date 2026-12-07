// Draws the StageView app icon and writes every size the asset catalog needs.
// Usage: swift scripts/make-icon.swift App/Assets.xcassets/AppIcon.appiconset
import AppKit

let outputDirectory = URL(fileURLWithPath: CommandLine.arguments[1])

func draw(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = CGFloat(size) / 1024
    NSGraphicsContext.current!.cgContext.scaleBy(x: scale, y: scale)

    // Background tile, on Apple's macOS icon grid (824pt body inside a 1024 canvas).
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(red: 0.20, green: 0.21, blue: 0.52, alpha: 1),
               ending: NSColor(red: 0.07, green: 0.07, blue: 0.20, alpha: 1))!.draw(in: tile, angle: -90)

    // Second screen, behind.
    NSColor(white: 1, alpha: 0.28).setFill()
    NSBezierPath(roundedRect: NSRect(x: 215, y: 470, width: 430, height: 262), xRadius: 26, yRadius: 26).fill()

    // Main screen with stand.
    NSColor.white.setFill()
    NSBezierPath(roundedRect: NSRect(x: 470, y: 270, width: 70, height: 80), xRadius: 8, yRadius: 8).fill()
    NSBezierPath(roundedRect: NSRect(x: 400, y: 250, width: 210, height: 34), xRadius: 17, yRadius: 17).fill()
    let frame = NSRect(x: 300, y: 330, width: 510, height: 320)
    NSBezierPath(roundedRect: frame, xRadius: 32, yRadius: 32).fill()
    let display = NSBezierPath(roundedRect: frame.insetBy(dx: 22, dy: 22), xRadius: 14, yRadius: 14)
    NSGradient(starting: NSColor(red: 1.0, green: 0.42, blue: 0.25, alpha: 1),
               ending: NSColor(red: 0.86, green: 0.10, blue: 0.22, alpha: 1))!.draw(in: display, angle: -90)

    // Play symbol.
    let play = NSBezierPath()
    play.move(to: NSPoint(x: 515, y: 425))
    play.line(to: NSPoint(x: 515, y: 555))
    play.line(to: NSPoint(x: 625, y: 490))
    play.close()
    NSColor.white.setFill()
    play.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// macOS asset catalog slots: (point size, scale).
let slots = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
var images: [String] = []
for (points, scale) in slots {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try! draw(size: points * scale).write(to: outputDirectory.appendingPathComponent(name))
    images.append(#"{ "idiom" : "mac", "scale" : "\#(scale)x", "size" : "\#(points)x\#(points)", "filename" : "\#(name)" }"#)
}
let contents = "{\n  \"images\" : [\n    " + images.joined(separator: ",\n    ")
    + "\n  ],\n  \"info\" : { \"author\" : \"xcode\", \"version\" : 1 }\n}\n"
try! contents.write(to: outputDirectory.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)
