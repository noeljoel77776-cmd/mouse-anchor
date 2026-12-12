import AppKit

/// Default colours for devices the user has not picked a colour for, plus the
/// bridge between the stored components and AppKit.
enum PointerPalette {
    /// Chosen to stay distinguishable on both light and dark desktops.
    static let colors: [PointerColor] = [
        PointerColor(red: 0.04, green: 0.52, blue: 1.00),   // blue
        PointerColor(red: 1.00, green: 0.27, blue: 0.23),   // red
        PointerColor(red: 0.20, green: 0.84, blue: 0.29),   // green
        PointerColor(red: 1.00, green: 0.62, blue: 0.04),   // orange
        PointerColor(red: 0.75, green: 0.35, blue: 0.95),   // purple
        PointerColor(red: 0.39, green: 0.82, blue: 1.00),   // cyan
        PointerColor(red: 1.00, green: 0.21, blue: 0.37),   // pink
        PointerColor(red: 1.00, green: 0.84, blue: 0.04)    // yellow
    ]

    /// Deterministic per device: Swift's Hasher is seeded per process, so a
    /// device would change colour on every launch if we used it.
    static func defaultColor(for deviceID: String) -> PointerColor {
        var total = 0
        for scalar in deviceID.unicodeScalars {
            total = (total &* 31 &+ Int(scalar.value)) % 100_003
        }
        return colors[total % colors.count]
    }
}

extension PointerColor {
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    var cgColor: CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    init(_ color: NSColor) {
        let converted = color.usingColorSpace(.sRGB) ?? .systemBlue
        self.init(red: Double(converted.redComponent),
                  green: Double(converted.greenComponent),
                  blue: Double(converted.blueComponent))
    }
}

/// The one place where CoreGraphics coordinates (origin top-left) are turned
/// into AppKit window coordinates (origin bottom-left of the primary display).
/// Everything else in this app stays in CoreGraphics space.
enum ScreenGeometry {
    static func appKitFrame(for cgBounds: CGRect) -> NSRect {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NSRect(x: cgBounds.minX,
                      y: primaryHeight - cgBounds.maxY,
                      width: cgBounds.width,
                      height: cgBounds.height)
    }

    /// A CoreGraphics point expressed inside a window that covers `cgBounds`.
    static func localPoint(_ point: CGPoint, in cgBounds: CGRect) -> NSPoint {
        NSPoint(x: point.x - cgBounds.minX, y: cgBounds.maxY - point.y)
    }
}
