// Composes a macOS-style 1024x1024 app icon: the source artwork centered on a
// rounded-square plate, on Apple's Big Sur icon grid (824pt plate, 185pt radius).
//
// usage: swift make-icon.swift <glyph.png> <out.png>

import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <glyph.png> <out.png>\n".utf8))
    exit(2)
}

let canvas: CGFloat = 1024
let plateInset: CGFloat = 100
let plateRadius: CGFloat = 185
let glyphSize: CGFloat = 660

guard let glyph = NSImage(contentsOfFile: arguments[1]) else {
    FileHandle.standardError.write(Data("cannot read \(arguments[1])\n".utf8))
    exit(1)
}

guard let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(canvas),
    pixelsHigh: Int(canvas),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else { exit(1) }

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSGraphicsContext.current?.imageInterpolation = .high

let plate = NSRect(
    x: plateInset,
    y: plateInset,
    width: canvas - 2 * plateInset,
    height: canvas - 2 * plateInset
)
let path = NSBezierPath(roundedRect: plate, xRadius: plateRadius, yRadius: plateRadius)
let plateGradient = NSGradient(colors: [
    NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1),
    NSColor(srgbRed: 0.914, green: 0.933, blue: 0.961, alpha: 1),
])
plateGradient?.draw(in: path, angle: -90)

// A hairline keeps the plate visible against a white window background.
NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.06).setStroke()
path.lineWidth = 2
path.stroke()

let glyphRect = NSRect(
    x: (canvas - glyphSize) / 2,
    y: (canvas - glyphSize) / 2,
    width: glyphSize,
    height: glyphSize
)
glyph.draw(in: glyphRect, from: .zero, operation: .sourceOver, fraction: 1.0)

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: arguments[2]))
