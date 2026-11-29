// Draws the Fav app icon at 1024x1024 on Apple's Big Sur icon grid
// (824pt plate, 185pt corner radius): a white magnifier on a sunset gradient
// with a lightning bolt in the lens.
//
// usage: swift make-icon.swift <out.png>

import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: make-icon.swift <out.png>\n".utf8))
    exit(2)
}

NSApplication.shared.setActivationPolicy(.prohibited)

let canvas: CGFloat = 1024
let plateInset: CGFloat = 100
let plateRadius: CGFloat = 185

func rgb(_ hex: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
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

let plate = NSBezierPath(
    roundedRect: NSRect(x: plateInset, y: plateInset,
                        width: canvas - 2 * plateInset, height: canvas - 2 * plateInset),
    xRadius: plateRadius, yRadius: plateRadius
)
NSGradient(colors: [rgb(0xFF9A3C), rgb(0xE0367A)])?.draw(in: plate, angle: -90)
// A hairline keeps the plate visible against a white window background.
NSColor(white: 0, alpha: 0.05).setStroke()
plate.lineWidth = 3
plate.stroke()

let center = CGPoint(x: 478, y: 560)
let radius: CGFloat = 200
let stroke: CGFloat = 90
let ring = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                       width: radius * 2, height: radius * 2))
ring.lineWidth = stroke
let handleStart = CGPoint(x: center.x + radius * 0.72, y: center.y - radius * 0.72)
let handle = NSBezierPath()
handle.move(to: handleStart)
handle.line(to: CGPoint(x: handleStart.x + 168 * 0.707, y: handleStart.y - 168 * 0.707))
handle.lineWidth = stroke
handle.lineCapStyle = .round

NSColor.white.setStroke()
ring.stroke()
handle.stroke()

let boltRect = NSRect(x: 410, y: 480, width: 136, height: 160)
let boltPoints: [(CGFloat, CGFloat)] = [
    (0.62, 1.00), (0.16, 0.46), (0.44, 0.46),
    (0.34, 0.00), (0.84, 0.58), (0.54, 0.58),
]
let bolt = NSBezierPath()
for (i, p) in boltPoints.enumerated() {
    let point = CGPoint(x: boltRect.minX + p.0 * boltRect.width,
                        y: boltRect.minY + p.1 * boltRect.height)
    if i == 0 { bolt.move(to: point) } else { bolt.line(to: point) }
}
bolt.close()
rgb(0xE0367A).setFill()
bolt.fill()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { exit(1) }
try png.write(to: URL(fileURLWithPath: arguments[1]))
