import AppKit

// MARK: - One glyph, one window

final class PointerWindow {
    enum Kind {
        case arrow      // parked on a display it does not currently own
        case ring       // tracks the real cursor
        case flash      // oversized, for the self-test
        case live       // a device's own pointer in independent mode
    }

    private let window: NSWindow
    private let view: PointerGlyphView
    private var visible = false

    var color: NSColor {
        get { view.color }
        set { view.color = newValue }
    }

    /// Padding around the arrow so its halo is not clipped at the window edge.
    static let tipInset: CGFloat = 20

    /// A window's Space membership is fixed the first time it is ordered on
    /// screen. Order it front on one display and move it to another and the
    /// window server never composites it there — `.canJoinAllSpaces` does not
    /// help, and neither does hiding and re-showing. So the frame is set here,
    /// before the window is ever ordered front, and the controller throws the
    /// window away rather than move it to another display.
    init(kind: Kind, anchor: CGPoint) {
        let size: NSSize
        switch kind {
        case .arrow: size = NSSize(width: 84, height: 104)
        case .ring: size = NSSize(width: 64, height: 64)
        case .flash: size = NSSize(width: 260, height: 320)
        case .live: size = NSSize(width: 84, height: 104)
        }
        view = PointerGlyphView(kind: kind)
        view.frame = NSRect(origin: .zero, size: size)

        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: .borderless,
                          backing: .buffered,
                          defer: false)
        window.contentView = view
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.level = NSWindow.Level(Int(CGWindowLevelForKey(.cursorWindow)) - 1)
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle,
                                     .fullScreenAuxiliary]

        switch kind {
        case .arrow, .flash, .live: tip(at: anchor)
        case .ring: centre(on: anchor)
        }
    }

    /// Put the arrow's tip on a CoreGraphics point. The tip sits `tipInset` in
    /// from the window's top-left corner, so the offset accounts for it.
    func tip(at point: CGPoint) {
        let appKit = Self.appKitPoint(point)
        window.setFrameOrigin(NSPoint(x: appKit.x - Self.tipInset,
                                      y: appKit.y - window.frame.height + Self.tipInset))
    }

    /// Centre the ring on a CoreGraphics point.
    func centre(on point: CGPoint) {
        let appKit = Self.appKitPoint(point)
        window.setFrameOrigin(NSPoint(x: appKit.x - window.frame.width / 2,
                                      y: appKit.y - window.frame.height / 2))
    }

    func show() {
        guard !visible else { return }
        visible = true
        window.orderFrontRegardless()
    }

    func hide() {
        guard visible else { return }
        visible = false
        window.orderOut(nil)
    }

    /// CoreGraphics (origin top-left) to AppKit global (origin bottom-left of the
    /// primary display). The only conversion in the overlay.
    private static func appKitPoint(_ point: CGPoint) -> NSPoint {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NSPoint(x: point.x, y: primaryHeight - point.y)
    }
}

final class PointerGlyphView: NSView {
    private let kind: PointerWindow.Kind
    var color: NSColor = .systemBlue {
        didSet {
            guard color != oldValue else { return }
            needsDisplay = true
        }
    }

    init(kind: PointerWindow.Kind) {
        self.kind = kind
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// Top-left origin, so the arrow can be sketched the way cursors are drawn.
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        switch kind {
        case .arrow: drawArrow(scale: 2.6, haloRadius: 26)
        case .live: drawArrow(scale: 2.2, haloRadius: 20)
        case .flash: drawArrow(scale: 11, haloRadius: 110)
        case .ring: drawRing()
        }
    }

    private func drawArrow(scale: CGFloat, haloRadius: CGFloat) {
        let inset = PointerWindow.tipInset
        let sketch: [NSPoint] = [
            NSPoint(x: 0, y: 0),
            NSPoint(x: 0, y: 18),
            NSPoint(x: 4.6, y: 13.4),
            NSPoint(x: 7.5, y: 20),
            NSPoint(x: 10.6, y: 18.6),
            NSPoint(x: 7.7, y: 12.2),
            NSPoint(x: 13.4, y: 12.2)
        ]
        let path = NSBezierPath()
        for (index, point) in sketch.enumerated() {
            let scaled = NSPoint(x: point.x * scale + inset, y: point.y * scale + inset)
            index == 0 ? path.move(to: scaled) : path.line(to: scaled)
        }
        path.close()

        // A soft disc of the same colour behind the glyph. A parked pointer has
        // to be spottable across the room, and a pale pointer colour on a pale
        // desktop is otherwise easy to miss entirely.
        let centre = NSPoint(x: inset + 7 * scale, y: inset + 10 * scale)
        let halo = NSBezierPath(ovalIn: NSRect(x: centre.x - haloRadius, y: centre.y - haloRadius,
                                               width: haloRadius * 2, height: haloRadius * 2))
        color.withAlphaComponent(0.20).setFill()
        halo.fill()
        color.withAlphaComponent(0.45).setStroke()
        halo.lineWidth = 1
        halo.stroke()

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.5)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.set()
        color.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        // Dark outline, like the system cursor: keeps a white or pale pointer
        // legible against a pale desktop.
        NSColor.black.withAlphaComponent(0.8).setStroke()
        path.lineWidth = 2
        path.lineJoinStyle = .round
        path.stroke()
    }

    private func drawRing() {
        let box = bounds.insetBy(dx: 8, dy: 8)
        let ring = NSBezierPath(ovalIn: box)

        // Faint wash inside the ring so the colour reads even at a glance.
        color.withAlphaComponent(0.14).setFill()
        ring.fill()

        NSColor.black.withAlphaComponent(0.35).setStroke()
        let halo = NSBezierPath(ovalIn: box.insetBy(dx: -2, dy: -2))
        halo.lineWidth = 2
        halo.stroke()

        color.withAlphaComponent(0.95).setStroke()
        ring.lineWidth = 4
        ring.stroke()
    }
}
