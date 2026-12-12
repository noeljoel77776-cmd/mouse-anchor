import AppKit

/// Draws a coloured pointer on every display.
///
/// macOS has exactly one cursor. The window server owns a single pointer with a
/// single focus, and no API creates a second one, so this does the next best
/// thing: every display keeps a pointer glyph in its device's colour, parked
/// where that device left the cursor, and the display currently holding the real
/// cursor gets a ring in the active device's colour.
///
/// Each glyph is its own small click-through window that gets moved around,
/// rather than one display-sized transparent window drawing into layers. A
/// full-display overlay whose only content is hand-added CALayers was not
/// composited on the secondary display at all; small windows with ordinary
/// `draw(_:)` content are reliable, and moving a window is cheap.
///
/// No event tap and no Accessibility permission: the cursor position comes from
/// polling `CGEvent.location`, which is unprivileged.
final class PointerOverlayController {
    private let devices: DeviceManager
    private let displays: DisplayManager
    private let store: ConfigurationStore

    private var parked: [String: PointerWindow] = [:]   // display UUID -> glyph
    private var ring: PointerWindow?
    private var timer: Timer?

    private var lastCursor: CGPoint = .zero
    private var idleTicks = 0
    private var parkedState: [String: String] = [:]     // for change-only logging
    private var ringDisplay: String?

    /// Independent-pointer mode owns the pointers and draws its own, so the
    /// parked overlay must stay down while it runs — including when something
    /// other than the user's preference asks for a refresh, which is how a
    /// display hot-plug or a wake from sleep used to start it back up on top.
    var isSuppressed: () -> Bool = { false }

    init(devices: DeviceManager, displays: DisplayManager, store: ConfigurationStore) {
        self.devices = devices
        self.displays = displays
        self.store = store
    }

    // MARK: - Lifecycle

    /// For the diagnostics snapshot.
    var glyphWindowCount: Int { parked.count + (ring == nil ? 0 : 1) }

    func applyPreference() {
        store.config.showPointerOverlay && !isSuppressed() ? start() : stop()
    }

    func start() {
        guard store.config.showPointerOverlay, !isSuppressed() else { return }
        rebuildWindows()
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        timer.tolerance = 1.0 / 120.0
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
        Log.info(.cursor, "pointer overlay on (\(displays.displays.count) display(s))")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        for window in parked.values { window.hide() }
        parked.removeAll()
        ring?.hide()
        ring = nil
        parkedState.removeAll()
        Log.info(.cursor, "pointer overlay off")
    }

    func refresh() {
        guard store.config.showPointerOverlay, !isSuppressed() else {
            stop()
            return
        }
        if timer == nil {
            start()
        } else {
            rebuildWindows()
            tick()
        }
    }

    // MARK: - Flash test

    /// Briefly shows an oversized glyph in the middle of every display, in that
    /// display's device colour. The quickest way to confirm the overlay is
    /// working and which monitor is which.
    func flash() {
        var windows: [PointerWindow] = []
        for display in displays.displays {
            let anchor = CGPoint(x: display.bounds.midX - 60, y: display.bounds.midY - 80)
            let window = PointerWindow(kind: .flash, anchor: anchor)
            let owner = owningDevice(of: display)
            window.color = owner.map { store.color(for: $0).nsColor } ?? .systemGray
            window.tip(at: anchor)
            window.show()
            windows.append(window)
            Log.info(.cursor, "flash on \(display.name) (\(owner ?? "unassigned"))")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            for window in windows { window.hide() }
        }
    }

    // MARK: - Windows

    private func rebuildWindows() {
        // Only prune here. Windows are created on first use, already sitting on
        // the display they belong to — see the note in PointerWindow.
        let wanted = Set(displays.displays.map(\.uuid))
        for (uuid, window) in parked where !wanted.contains(uuid) {
            window.hide()
            parked.removeValue(forKey: uuid)
            parkedState.removeValue(forKey: uuid)
        }
    }

    // MARK: - Per-frame update

    private func tick() {
        guard let cursor = CGEvent(source: nil)?.location else { return }

        if cursor == lastCursor {
            idleTicks += 1
        } else {
            idleTicks = 0
            lastCursor = cursor
        }
        // Nothing has moved in two seconds: drop to a tenth of the rate, but keep
        // ticking so movement is picked up on the next frame.
        if idleTicks > 120 && idleTicks % 6 != 0 { return }

        let activeID = devices.activeDeviceID
        let liveDisplay = displays.display(containing: cursor)

        if let activeID, let liveDisplay {
            // The ring crosses displays, and a window cannot change the Space it
            // was first shown on, so it is rebuilt whenever the display changes.
            if ringDisplay != liveDisplay.uuid || ring == nil {
                ring?.hide()
                ring = PointerWindow(kind: .ring, anchor: cursor)
                ringDisplay = liveDisplay.uuid
            }
            ring?.color = store.color(for: activeID).nsColor
            ring?.centre(on: cursor)
            ring?.show()
        } else {
            ring?.hide()
        }

        for display in displays.displays {
            // The display holding the real cursor does not need a parked glyph;
            // the ring is already there.
            if liveDisplay?.uuid == display.uuid {
                parked[display.uuid]?.hide()
                note(display.uuid, "hidden (holds cursor)")
                continue
            }
            guard let owner = owningDevice(of: display) else {
                parked[display.uuid]?.hide()
                note(display.uuid, "hidden (unassigned)")
                continue
            }
            let point = clamp(store.rememberedPoint(device: owner, display: display.uuid)
                ?? CGPoint(x: display.bounds.midX, y: display.bounds.midY),
                              to: display.bounds)
            let window = parkedWindow(for: display, anchor: point)
            window.color = store.color(for: owner).nsColor
            window.tip(at: point)
            window.show()
            note(display.uuid, "\(owner) at \(Int(point.x)),\(Int(point.y))")
        }
    }

    /// A display's parked glyph, created on demand at the position it will
    /// occupy so its first appearance is already on the right display.
    private func parkedWindow(for display: DisplayInfo, anchor: CGPoint) -> PointerWindow {
        if let existing = parked[display.uuid] { return existing }
        let created = PointerWindow(kind: .arrow, anchor: anchor)
        parked[display.uuid] = created
        Log.info(.cursor, "glyph window created for \(display.name)")
        return created
    }

    /// Log only when a display's glyph actually changes state — this runs 60
    /// times a second.
    private func note(_ uuid: String, _ state: String) {
        guard parkedState[uuid] != state else { return }
        parkedState[uuid] = state
        let name = displays.display(uuid: uuid)?.name ?? uuid
        Log.info(.cursor, "parked pointer on \(name): \(state)")
    }

    /// The device assigned to this display. If several are, the active one wins,
    /// otherwise the first by ID, so the glyph does not flicker frame to frame.
    private func owningDevice(of display: DisplayInfo) -> String? {
        let assigned = store.config.assignments
            .filter { $0.value == .display(display.uuid) }
            .map(\.key)
        guard !assigned.isEmpty else { return nil }
        if let active = devices.activeDeviceID, assigned.contains(active) { return active }
        return assigned.sorted().first
    }

    private func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        let inset = bounds.insetBy(dx: 2, dy: 2)
        return CGPoint(x: min(max(point.x, inset.minX), inset.maxX),
                       y: min(max(point.y, inset.minY), inset.maxY))
    }
}
