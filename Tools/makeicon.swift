import AppKit

/// Draws the MouseAnchor icon: two displays, and a pointer anchored to one of
/// them. Rendered per size rather than scaled, so the 16pt version can drop
/// detail the 1024pt version keeps.
func drawIcon(side: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: side, height: side))
    image.lockFocus()
    defer { image.unlockFocus() }

    let unit = side / 1024
    let context = NSGraphicsContext.current?.cgContext
    context?.setAllowsAntialiasing(true)
    context?.interpolationQuality = .high

    // macOS app icons sit in a rounded square with a ~180/1024 corner radius.
    let plate = NSRect(x: 64 * unit, y: 64 * unit, width: 896 * unit, height: 896 * unit)
    let squircle = NSBezierPath(roundedRect: plate,
                               xRadius: 200 * unit, yRadius: 200 * unit)

    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()
    let backdrop = NSGradient(colors: [
        NSColor(srgbRed: 0.13, green: 0.16, blue: 0.28, alpha: 1),
        NSColor(srgbRed: 0.05, green: 0.06, blue: 0.12, alpha: 1)
    ])
    backdrop?.draw(in: plate, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    let detailed = side >= 64

    // The two displays: the assigned one lit, the other dim.
    func screen(_ rect: NSRect, fill: NSColor, stroke: NSColor, radius: CGFloat) {
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        fill.setFill()
        path.fill()
        stroke.setStroke()
        path.lineWidth = 12 * unit
        path.stroke()
    }

    let far = NSRect(x: 200 * unit, y: 470 * unit, width: 300 * unit, height: 220 * unit)
    let near = NSRect(x: 470 * unit, y: 330 * unit, width: 380 * unit, height: 280 * unit)

    screen(far,
           fill: NSColor(srgbRed: 0.24, green: 0.51, blue: 1.0, alpha: 0.20),
           stroke: NSColor(srgbRed: 0.42, green: 0.64, blue: 1.0, alpha: 0.80),
           radius: 30 * unit)
    screen(near,
           fill: NSColor(srgbRed: 1.0, green: 0.66, blue: 0.22, alpha: 0.16),
           stroke: NSColor(srgbRed: 1.0, green: 0.74, blue: 0.32, alpha: 1.0),
           radius: 36 * unit)

    // The pointer, tip landing inside the lit display.
    let tip = NSPoint(x: 556 * unit, y: 566 * unit)
    let sketch: [NSPoint] = [
        NSPoint(x: 0, y: 0), NSPoint(x: 0, y: -196), NSPoint(x: 50, y: -146),
        NSPoint(x: 82, y: -217), NSPoint(x: 115, y: -202), NSPoint(x: 83, y: -133),
        NSPoint(x: 146, y: -133)
    ]
    let arrow = NSBezierPath()
    for (index, point) in sketch.enumerated() {
        let p = NSPoint(x: tip.x + point.x * unit, y: tip.y + point.y * unit)
        index == 0 ? arrow.move(to: p) : arrow.line(to: p)
    }
    arrow.close()

    NSGraphicsContext.saveGraphicsState()
    if detailed {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        shadow.shadowBlurRadius = 26 * unit
        shadow.shadowOffset = NSSize(width: 0, height: -10 * unit)
        shadow.set()
    }
    NSColor.white.setFill()
    arrow.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSColor(srgbRed: 0.06, green: 0.07, blue: 0.13, alpha: 0.9).setStroke()
    arrow.lineWidth = 13 * unit
    arrow.lineJoinStyle = .round
    arrow.stroke()

    // The anchor: a dot pinning the pointer to that display.
    if detailed {
        let dot = NSBezierPath(ovalIn: NSRect(x: tip.x - 30 * unit, y: tip.y - 30 * unit,
                                              width: 60 * unit, height: 60 * unit))
        NSColor(srgbRed: 1.0, green: 0.72, blue: 0.30, alpha: 1).setFill()
        dot.fill()
        NSColor(srgbRed: 0.06, green: 0.07, blue: 0.13, alpha: 0.9).setStroke()
        dot.lineWidth = 11 * unit
        dot.stroke()
    }

    return image
}

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)

// The set iconutil expects.
let variants: [(name: String, side: CGFloat)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024)
]

for variant in variants {
    let image = drawIcon(side: variant.side)
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else {
        print("failed \(variant.name)")
        continue
    }
    let url = URL(fileURLWithPath: output).appendingPathComponent(variant.name + ".png")
    try? png.write(to: url)
}
print("wrote \(variants.count) variants to \(output)")
