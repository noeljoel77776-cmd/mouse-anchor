import AppKit
import CoreGraphics
import Foundation

/// Decides where the cursor belongs when the active device changes, and puts it
/// there.
///
/// Every coordinate below is CoreGraphics: origin top-left, y increasing
/// downward. AppKit is never consulted, so there is no axis to flip.
final class CursorController {
    private let displays: DisplayManager
    private let store: ConfigurationStore

    /// Supplied by the app: which device currently owns the cursor.
    var activeDevice: () -> String? = { nil }
    /// True while independent-pointer mode is doing its own clamping.
    var isSupersededByIndependentMode: () -> Bool = { false }
    /// True while the cursor must be free to go anywhere — the app's own window
    /// is open, for instance, and may be sitting on another display.
    var isConfinementSuspended: () -> Bool = { false }

    private var confinement: Timer?

    init(displays: DisplayManager, store: ConfigurationStore) {
        self.displays = displays
        self.store = store
    }

    // MARK: - Confinement

    /// Without this the cursor is free to be dragged onto a neighbouring screen,
    /// and the assignment only reasserts itself on the next device switch. With
    /// it, a device assigned to a display keeps the cursor on that display, so
    /// each monitor answers to one device.
    ///
    /// Position is polled rather than tapped: reading `CGEvent.location` needs no
    /// Accessibility permission, and a warp only happens when the cursor has
    /// actually strayed.
    func startConfinement() {
        guard confinement == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.enforceConfinement()
        }
        timer.tolerance = 1.0 / 120.0
        RunLoop.main.add(timer, forMode: .common)
        confinement = timer
        Log.info(.cursor, "cursor confinement running")
    }

    var isConfinementRunning: Bool { confinement != nil }

    func stopConfinement() {
        confinement?.invalidate()
        confinement = nil
    }

    private func enforceConfinement() {
        // Holding Control is the escape hatch: it lets a confined device cross
        // to another display for as long as it is held, so a window can still be
        // dragged between screens.
        guard store.config.confineToDisplay,
              !NSEvent.modifierFlags.contains(.control),
              !isConfinementSuspended(),
              !isSupersededByIndependentMode(),
              let deviceID = activeDevice(),
              case .display(let uuid) = store.assignment(for: deviceID),
              let display = displays.display(uuid: uuid),
              let location = currentLocation,
              !display.bounds.contains(location) else { return }

        let point = clamp(location, to: display.bounds)
        warp(to: point)
        if store.config.rememberPositionPerDisplay {
            store.remember(point, device: deviceID, display: uuid)
        }
    }

    var currentLocation: CGPoint? {
        CGEvent(source: nil)?.location
    }

    func handleActivation(deviceID: String, previous: String?) {
        guard let location = currentLocation else {
            Log.error(.cursor, "no cursor location available")
            return
        }

        if let previous {
            saveOutgoingPosition(for: previous, cursorAt: location)
        }

        switch store.assignment(for: deviceID) {
        case .ignored:
            return
        case .unmanaged:
            Log.debug(.cursor, "\(deviceID) is unmanaged; leaving cursor alone")
            return
        case .display(let uuid):
            guard let target = displays.display(uuid: uuid) else {
                // Assignment is kept; the display may come back.
                Log.info(.cursor, "display \(uuid) not connected; leaving cursor alone")
                return
            }
            guard !target.bounds.contains(location) else {
                Log.debug(.cursor, "already on \(target.name)")
                return
            }
            let point = destination(for: deviceID, on: target)
            warp(to: point)
            Log.info(.cursor, "warped to \(target.name) at \(Int(point.x)),\(Int(point.y))")
        }
    }

    // MARK: - Position memory

    private func saveOutgoingPosition(for deviceID: String, cursorAt location: CGPoint) {
        guard store.config.rememberPositionPerDisplay else { return }
        guard case .display(let uuid) = store.assignment(for: deviceID) else { return }
        // Only record it if the cursor is still on the display that device owns;
        // otherwise we would memorise a point the user reached by hand-dragging
        // onto someone else's screen.
        guard let display = displays.display(uuid: uuid),
              display.bounds.contains(location) else { return }
        store.remember(location, device: deviceID, display: uuid)
    }

    private func destination(for deviceID: String, on display: DisplayInfo) -> CGPoint {
        if store.config.rememberPositionPerDisplay,
           let remembered = store.rememberedPoint(device: deviceID, display: display.uuid) {
            return clamp(remembered, to: display.bounds)
        }
        return CGPoint(x: display.bounds.midX, y: display.bounds.midY)
    }

    /// A remembered point can fall outside the display after a resolution
    /// change, and a point exactly on the far edge lands on the neighbour.
    private func clamp(_ point: CGPoint, to bounds: CGRect) -> CGPoint {
        let inset = bounds.insetBy(dx: 1, dy: 1)
        return CGPoint(x: min(max(point.x, inset.minX), inset.maxX),
                       y: min(max(point.y, inset.minY), inset.maxY))
    }

    // MARK: - The warp

    /// `CGWarpMouseCursorPosition` disassociates the physical device from the
    /// cursor and suppresses local events for ~0.25s afterwards, which feels
    /// exactly like a hang. Both calls below are needed; either one alone still
    /// stutters.
    private func warp(to point: CGPoint) {
        CGEventSource(stateID: .combinedSessionState)?
            .setLocalEventsFilterDuringSuppressionState(
                [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
                state: .eventSuppressionStateSuppressionInterval)
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }
}
