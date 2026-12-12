import AppKit

// Draw the icon at each native size so the small glyph stays aligned.
let output = URL(fileURLWithPath: CommandLine.arguments[1])
let variants = [(16, 1, "icp4"), (16, 2, "ic11"), (32, 1, "icp5"), (32, 2, "ic12"),
                (128, 1, "ic07"), (128, 2, "ic13"), (256, 1, "ic08"), (256, 2, "ic14"),
                (512, 1, "ic09"), (512, 2, "ic10")]

func icnsChunk(_ type: String, _ payload: Data) -> Data {
    var chunk = Data(type.utf8)
    var length = UInt32(payload.count + 8).bigEndian
    withUnsafeBytes(of: &length) { chunk.append(contentsOf: $0) }
    chunk.append(payload)
    return chunk
}

var representations = Data()
for (size, scale, type) in variants {
    let pixels = size * scale
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(pixels) / 128, y: CGFloat(pixels) / 128)

    let background = NSBezierPath(roundedRect: NSRect(x: 8, y: 8, width: 112, height: 112),
                                  xRadius: 26, yRadius: 26)
    NSGradient(starting: NSColor(srgbRed: 0.12, green: 0.16, blue: 0.28, alpha: 1),
               ending: NSColor(srgbRed: 0.11, green: 0.33, blue: 0.43, alpha: 1))!
        .draw(in: background, angle: 65)
    for y in [39.0, 68.0] {
        NSColor(srgbRed: 0.85, green: 0.96, blue: 0.97, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 30, y: y, width: 68, height: 20), xRadius: 6, yRadius: 6).fill()
        NSColor(srgbRed: 0.10, green: 0.50, blue: 0.45, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 39, y: y + 6, width: 8, height: 8)).fill()
        NSBezierPath(roundedRect: NSRect(x: 57, y: y + 8, width: 28, height: 4), xRadius: 2, yRadius: 2).fill()
    }
    NSGraphicsContext.restoreGraphicsState()

    let png = bitmap.representation(using: .png, properties: [:])!
    representations.append(icnsChunk(type, png))
}
try icnsChunk("icns", representations).write(to: output)
