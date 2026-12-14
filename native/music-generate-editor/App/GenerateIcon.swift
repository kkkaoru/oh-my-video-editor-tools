// Draws AppIcon.icns: a dark rounded square with a waveform over piano keys.
// Run: swift App/GenerateIcon.swift App/AppIcon.icns
import AppKit

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.icns"
let side = 1024

func render(_ pixels: Int) -> Data {
    let size = NSSize(width: pixels, height: pixels)
    let image = NSImage(size: size)
    image.lockFocus()
    let scale = CGFloat(pixels) / CGFloat(side)

    let bounds = NSRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels))
    let radius = 180 * scale
    let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 40 * scale, dy: 40 * scale), xRadius: radius, yRadius: radius)
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.20, alpha: 1),
        NSColor(calibratedRed: 0.20, green: 0.10, blue: 0.34, alpha: 1),
    ])!
    gradient.draw(in: path, angle: -60)

    // Piano keys across the lower half.
    let keyArea = NSRect(x: 150 * scale, y: 150 * scale, width: 724 * scale, height: 260 * scale)
    NSColor(calibratedWhite: 0.96, alpha: 1).setFill()
    NSBezierPath(roundedRect: keyArea, xRadius: 18 * scale, yRadius: 18 * scale).fill()
    let whiteKeys = 10
    let keyWidth = keyArea.width / CGFloat(whiteKeys)
    NSColor(calibratedWhite: 0.15, alpha: 1).setFill()
    for index in 0..<whiteKeys where index % 7 != 2 && index % 7 != 6 {
        let x = keyArea.minX + CGFloat(index) * keyWidth + keyWidth * 0.62
        NSBezierPath(rect: NSRect(x: x, y: keyArea.midY, width: keyWidth * 0.55, height: keyArea.height / 2)).fill()
    }

    // Waveform above the keys.
    let wave = NSBezierPath()
    let centre = 620 * scale
    let amplitude = 150 * scale
    let width = 760 * scale
    let origin = (CGFloat(pixels) - width) / 2
    var x = origin
    wave.move(to: NSPoint(x: x, y: centre))
    let samples = 220
    for index in 1...samples {
        let t = Double(index) / Double(samples)
        x = origin + width * CGFloat(t)
        let envelope = sin(Double.pi * t)
        let value = sin(t * Double.pi * 9) * envelope * 0.75 + sin(t * Double.pi * 23) * envelope * 0.25
        wave.line(to: NSPoint(x: x, y: centre + amplitude * CGFloat(value)))
    }
    wave.lineWidth = 16 * scale
    wave.lineCapStyle = .round
    wave.lineJoinStyle = .round
    NSColor(calibratedRed: 0.35, green: 0.85, blue: 0.95, alpha: 1).setStroke()
    wave.stroke()

    image.unlockFocus()

    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for suffix in ["", "@2x"] {
        let pixels = suffix.isEmpty ? base : base * 2
        let name = "icon_\(base)x\(base)\(suffix).png"
        try render(pixels).write(to: iconset.appending(path: name))
    }
}
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", output]
try process.run()
process.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
guard process.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed\n".utf8))
    exit(1)
}
print(output)
