import AppKit
import ApplicationServices

/// Independent pointers: every mouse moves its own pointer, at the same time.
///
/// How it works, and what it cannot do:
///
/// * Each device's pointer position is integrated from that device's raw HID
///   deltas, so all pointers move simultaneously and independently. This part is
///   real.
/// * An event tap swallows the mice's own mouse events, so the devices no longer
///   drag the single system cursor around between them.
/// * macOS has exactly one focus. So one pointer at a time is the *focused* one:
///   the real system cursor is kept on it, which is what makes hover, menus and
///   typing work. Clicking with another device moves focus to that device.
///
/// The consequence, unavoidable on this OS: two people can move two pointers at
/// once and each can click where it points, but they take turns owning focus.
/// A drag belongs to the focused pointer for its duration.
///
/// Requires Accessibility (the event tap). The tap dies with the process, so a
/// crash restores normal mouse behaviour immediately.
final class IndependentPointerController {
    private let devices: DeviceManager
    private let displays: DisplayManager
    private let store: ConfigurationStore

    private(set) var isActive = false
    /// Temporarily stood down (the settings window is open), as opposed to off.
    var isSuspended: Bool { wasActiveBeforeSuspend }

    /// Marks the events this class posts, so the tap passes them through
    /// instead of eating its own output.
    private static let ownEventMarker: Int64 = 0x4D4F5553  // 'MOUS'

    private struct Pointer {
        var position: CGPoint
        var window: PointerWindow?
        var displayUUID: String?
        var buttonsDown: Set<Int> = []
    }

    private var pointers: [String: Pointer] = [:]
    /// HID deltas waiting to be applied on the next frame, per device.
    private var pendingDelta: [String: CGPoint] = [:]
    private var motionTimer: Timer?
    private var tapTimeouts = 0
    private var wasActiveBeforeSuspend = false
    private var lastClick: (device: String, time: Date, point: CGPoint, count: Int64)?
    private var focusedDevice: String?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var lastInput = Date()
    private var watchdog: Timer?
    /// Tap events swallowed since the last HID report we could attribute.
    private var consumedSinceHID = 0

    var onStateChanged: (() -> Void)?

    /// For the diagnostics snapshot.
    var currentFocusedDevice: String? { focusedDevice }
    var currentPointerPositions: [String: CGPoint] {
        pointers.mapValues(\.position)
    }

    init(devices: DeviceManager, displays: DisplayManager, store: ConfigurationStore) {
        self.devices = devices
        self.displays = displays
        self.store = store
    }

    // MARK: - Permission

    var hasAccessibility: Bool {
        AXIsProcessTrusted()
    }

    @discardableResult
    func requestAccessibility() -> Bool {
        if AXIsProcessTrusted() { return true }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    // MARK: - Lifecycle

    func enable() -> Bool {
        guard !isActive else { return true }
        guard hasAccessibility else {
            Log.error(.cursor, "independent pointers need Accessibility")
            requestAccessibility()
            return false
        }
        guard installTap() else { return false }

        for device in devices.connectedDevices { seedPointer(for: device.id) }
        focusedDevice = devices.activeDeviceID ?? devices.connectedDevices.first?.id

        devices.onDeviceMoved = { [weak self] id, dx, dy in self?.moved(id, dx, dy) }
        devices.onDeviceButton = { [weak self] id, usage, down in self?.button(id, usage, down) }
        devices.onDeviceScrolled = { [weak self] id, amount in self?.scrolled(id, amount) }

        isActive = true
        wasActiveBeforeSuspend = false
        // Written through immediately, not on the debounced timer: a force quit
        // is exactly the case this flag exists to record.
        store.updateNow { $0.independentSessionOpen = true }
        redrawAll()
        let motion = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            self?.applyPendingMotion()
        }
        motion.tolerance = 1.0 / 120.0
        RunLoop.main.add(motion, forMode: .common)
        motionTimer = motion
        tapTimeouts = 0
        startWatchdog()
        Log.info(.cursor, "independent pointers ON (\(pointers.count) device(s))")
        onStateChanged?()
        return true
    }

    func disable() {
        // Cleared before the guard, not after it. Switching the mode off while
        // it was stood down for the settings window used to leave this set, and
        // closing the window then brought the mode straight back — the off
        // switch did nothing.
        wasActiveBeforeSuspend = false
        store.updateNow { $0.independentSessionOpen = false }
        guard isActive else { return }
        isActive = false
        devices.onDeviceMoved = nil
        devices.onDeviceButton = nil
        devices.onDeviceScrolled = nil
        removeTap()
        motionTimer?.invalidate()
        motionTimer = nil
        pendingDelta.removeAll()
        watchdog?.invalidate()
        watchdog = nil
        for (_, pointer) in pointers { pointer.window?.hide() }
        pointers.removeAll()
        focusedDevice = nil
        Log.info(.cursor, "independent pointers OFF")
        onStateChanged?()
    }

    /// Hand control back to the real cursor for a while — used while the app's
    /// own window is open, so its controls respond to ordinary hardware events
    /// rather than synthesised ones.
    func suspend() {
        guard isActive else { return }
        disable()
        wasActiveBeforeSuspend = true
        Log.info(.cursor, "independent pointers suspended")
    }

    /// Asked for while the mode must stay stood down — the settings window is
    /// open. Starting it there would take the mouse away from the very controls
    /// the user is operating, so it is armed instead and starts on close.
    func armForResume() {
        guard !isActive else { return }
        wasActiveBeforeSuspend = true
        Log.info(.cursor, "independent pointers armed; starting when the window closes")
        onStateChanged?()
    }

    /// If the tap is swallowing mouse events but no HID reports are arriving to
    /// drive the pointers from, the mice are effectively dead and the user is
    /// stuck. Bail out in that case only.
    ///
    /// Idleness is not that case: someone reading a page for a minute produces
    /// neither tap events nor HID reports, and must not trip this.
    private func startWatchdog() {
        lastInput = Date()
        consumedSinceHID = 0
        watchdog = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.isActive else { return }
            guard self.consumedSinceHID > 40,
                  Date().timeIntervalSince(self.lastInput) > 3 else { return }
            Log.error(.cursor, "swallowed \(self.consumedSinceHID) events with no HID to "
                            + "attribute them to; disabling independent pointers")
            self.disable()
            self.store.update { $0.independentPointers = false }
        }
    }

    // MARK: - Event tap

    private func installTap() -> Bool {
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.otherMouseUp.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(tap: .cghidEventTap,
                                         place: .headInsertEventTap,
                                         options: .defaultTap,
                                         eventsOfInterest: mask,
                                         callback: independentPointerTapCallback,
                                         userInfo: context) else {
            Log.error(.cursor, "could not create the event tap")
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.tapSource = source
        return true
    }

    private func removeTap() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil
        tapSource = nil
    }

    fileprivate func handleTap(proxy: CGEventTapProxy, type: CGEventType,
                               event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tapTimeouts += 1
            if tapTimeouts > 2 {
                Log.error(.cursor, "event tap disabled \(tapTimeouts)x; giving up on "
                                + "independent pointers rather than thrashing")
                DispatchQueue.main.async { [weak self] in
                    self?.disable()
                    self?.store.update { $0.independentPointers = false }
                }
                return Unmanaged.passUnretained(event)
            }
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard isActive else { return Unmanaged.passUnretained(event) }
        // Our own synthesised events must pass, or clicks would never land.
        if event.getIntegerValueField(.eventSourceUserData) == Self.ownEventMarker {
            return Unmanaged.passUnretained(event)
        }
        // Everything else from the mice is swallowed: pointers are driven from
        // HID instead, so the devices must not move the system cursor.
        consumedSinceHID += 1
        return nil
    }

    // MARK: - Input

    /// A mouse reports X and Y as separate HID values, at up to 1000 Hz. Doing a
    /// cursor warp, a synthesised event and a window move on every one of them
    /// wedged the main thread badly enough that the window server killed the
    /// app, so deltas are only accumulated here and applied once per frame.
    private func moved(_ id: String, _ dx: Int, _ dy: Int) {
        guard isActive else { return }
        lastInput = Date()
        consumedSinceHID = 0
        seedPointer(for: id)
        let pending = pendingDelta[id] ?? .zero
        pendingDelta[id] = CGPoint(x: pending.x + CGFloat(dx), y: pending.y + CGFloat(dy))
    }

    /// A device's pointer starts at the centre of the display it owns, or
    /// wherever the cursor is if it owns nothing. Does nothing if it already
    /// has one.
    private func seedPointer(for id: String) {
        guard pointers[id] == nil else { return }
        var start = CGEvent(source: nil)?.location ?? .zero
        if case .display(let uuid) = store.assignment(for: id),
           let display = displays.display(uuid: uuid) {
            start = CGPoint(x: display.bounds.midX, y: display.bounds.midY)
        }
        pointers[id] = Pointer(position: clamp(start, for: id))
    }

    /// One frame: at most one warp and one synthesised move for the focused
    /// pointer, plus a window move per visible glyph.
    private func applyPendingMotion() {
        guard isActive, !pendingDelta.isEmpty else { return }
        let speed = max(0.2, min(4, store.config.pointerSpeed))
        let deltas = pendingDelta
        pendingDelta.removeAll(keepingCapacity: true)

        for (id, delta) in deltas {
            guard var pointer = pointers[id] else { continue }
            pointer.position = clamp(CGPoint(x: pointer.position.x + delta.x * speed,
                                             y: pointer.position.y + delta.y * speed),
                                     for: id)
            pointers[id] = pointer

            if id == focusedDevice {
                place(cursorAt: pointer.position)
                postSynthetic(pointer.buttonsDown.isEmpty ? .mouseMoved : .leftMouseDragged,
                              at: pointer.position, button: .left)
            }
            redraw(id)
        }
    }

    /// Buttons act immediately, but any accumulated movement is applied first or
    /// the click would land where the pointer used to be.
    private func flushMotion(for id: String) {
        guard let delta = pendingDelta[id], var pointer = pointers[id] else { return }
        let speed = max(0.2, min(4, store.config.pointerSpeed))
        pointer.position = clamp(CGPoint(x: pointer.position.x + delta.x * speed,
                                         y: pointer.position.y + delta.y * speed),
                                 for: id)
        pointers[id] = pointer
        pendingDelta.removeValue(forKey: id)
    }

    private func button(_ id: String, _ usage: Int, _ down: Bool) {
        guard isActive else { return }
        lastInput = Date()
        consumedSinceHID = 0
        // A device plugged in after the mode started has no pointer until it
        // moves. Its clicks are being swallowed by the tap meanwhile, so
        // without this a new mouse is simply dead until nudged.
        seedPointer(for: id)
        flushMotion(for: id)
        guard var pointer = pointers[id] else { return }
        let button: CGMouseButton = usage == 2 ? .right : (usage == 3 ? .center : .left)

        if down {
            pointer.buttonsDown.insert(usage)
            // Clicking is what hands focus over — the one part that cannot be
            // simultaneous, because macOS has a single focus.
            if focusedDevice != id {
                focusedDevice = id
                Log.info(.cursor, "focus -> \(devices.devices[id]?.name ?? id)")
                redrawAll()
            }
            place(cursorAt: pointer.position)
            postSynthetic(down: true, button: button, at: pointer.position, device: id)
        } else {
            pointer.buttonsDown.remove(usage)
            postSynthetic(down: false, button: button, at: pointer.position, device: id)
        }
        pointers[id] = pointer
    }

    private func scrolled(_ id: String, _ amount: Int) {
        guard isActive else { return }
        seedPointer(for: id)
        guard let pointer = pointers[id] else { return }
        lastInput = Date()
        consumedSinceHID = 0
        if focusedDevice != id {
            focusedDevice = id
            redrawAll()
        }
        place(cursorAt: pointer.position)
        guard let event = CGEvent(scrollWheelEvent2Source: eventSource, units: .line,
                                  wheelCount: 1, wheel1: Int32(amount), wheel2: 0, wheel3: 0) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.ownEventMarker)
        // Posted downstream of our own tap, which sits at the HID level, so
        // synthesised events are never fed back through this class.
        event.post(tap: .cgSessionEventTap)
    }

    // MARK: - Output

    private lazy var eventSource: CGEventSource? = {
        let source = CGEventSource(stateID: .privateState)
        source?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval)
        return source
    }()

    /// The suppression a warp causes is attributed to the session state, not to
    /// the private source the synthesised events come from, so lifting the
    /// filter on that source alone does nothing: local events stayed suppressed
    /// for ~0.25s after every warp, and this mode warps 60 times a second while
    /// a pointer is moving. Same treatment as CursorController.warp.
    private lazy var suppressionSource: CGEventSource? = {
        CGEventSource(stateID: .combinedSessionState)
    }()

    private func place(cursorAt point: CGPoint) {
        suppressionSource?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval)
        CGWarpMouseCursorPosition(point)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    private func postSynthetic(_ type: CGEventType, at point: CGPoint, button: CGMouseButton) {
        guard let event = CGEvent(mouseEventSource: eventSource, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: button) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.ownEventMarker)
        // Posted downstream of our own tap, which sits at the HID level, so
        // synthesised events are never fed back through this class.
        event.post(tap: .cgSessionEventTap)
    }

    private func postSynthetic(down: Bool, button: CGMouseButton, at point: CGPoint,
                               device: String) {
        let type: CGEventType
        switch (button, down) {
        case (.left, true): type = .leftMouseDown
        case (.left, false): type = .leftMouseUp
        case (.right, true): type = .rightMouseDown
        case (.right, false): type = .rightMouseUp
        default: type = down ? .otherMouseDown : .otherMouseUp
        }

        guard let event = CGEvent(mouseEventSource: eventSource, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: button) else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.ownEventMarker)
        // Without a click count, double-clicks never register and menus behave
        // oddly; without posting at the HID level, AppKit's menu tracking
        // ignores the click entirely — which is what stopped the display picker
        // from opening.
        event.setIntegerValueField(.mouseEventClickState, value: clickState(for: device,
                                                                           at: point,
                                                                           down: down))
        event.post(tap: .cghidEventTap)
    }

    /// 1, 2 or 3 for single, double and triple clicks, using the same distance
    /// and interval rules the window server applies.
    private func clickState(for device: String, at point: CGPoint, down: Bool) -> Int64 {
        if !down, let last = lastClick, last.device == device { return last.count }
        let now = Date()
        var count: Int64 = 1
        if let last = lastClick, last.device == device,
           now.timeIntervalSince(last.time) < NSEvent.doubleClickInterval,
           hypot(point.x - last.point.x, point.y - last.point.y) < 5 {
            count = min(3, last.count + 1)
        }
        if down { lastClick = (device, now, point, count) }
        return count
    }

    // MARK: - Drawing

    private func redrawAll() {
        for id in pointers.keys { redraw(id) }
    }

    private func redraw(_ id: String) {
        guard isActive, var pointer = pointers[id] else { return }

        // The focused pointer *is* the real cursor; drawing a glyph under it
        // would just look like two cursors stuck together.
        if id == focusedDevice {
            pointer.window?.hide()
            pointers[id] = pointer
            return
        }
        let display = displays.display(containing: pointer.position)
        // A window cannot change the Space it first appeared on, so it is rebuilt
        // when its pointer crosses to another display.
        if pointer.window == nil || pointer.displayUUID != display?.uuid {
            pointer.window?.hide()
            pointer.window = PointerWindow(kind: .live, anchor: pointer.position)
            pointer.displayUUID = display?.uuid
        }
        pointer.window?.color = store.color(for: id).nsColor
        pointer.window?.tip(at: pointer.position)
        pointer.window?.show()
        pointers[id] = pointer
    }

    /// A device assigned to a display keeps its pointer on that display: that is
    /// what makes each monitor answer to one mouse. Unassigned devices roam the
    /// whole desktop.
    private func clamp(_ point: CGPoint, for deviceID: String) -> CGPoint {
        if store.config.confineToDisplay,
           !NSEvent.modifierFlags.contains(.control),
           case .display(let uuid) = store.assignment(for: deviceID),
           let display = displays.display(uuid: uuid) {
            let inset = display.bounds.insetBy(dx: 2, dy: 2)
            return CGPoint(x: min(max(point.x, inset.minX), inset.maxX),
                           y: min(max(point.y, inset.minY), inset.maxY))
        }
        return clampToDesktop(point)
    }

    private func clampToDesktop(_ point: CGPoint) -> CGPoint {
        if let display = displays.display(containing: point) {
            _ = display
            return point
        }
        // Off every display: put it back on the nearest one rather than letting
        // it drift into nowhere.
        var best: CGPoint = point
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for display in displays.displays {
            let inset = display.bounds.insetBy(dx: 2, dy: 2)
            let candidate = CGPoint(x: min(max(point.x, inset.minX), inset.maxX),
                                    y: min(max(point.y, inset.minY), inset.maxY))
            let distance = hypot(candidate.x - point.x, candidate.y - point.y)
            if distance < bestDistance {
                bestDistance = distance
                best = candidate
            }
        }
        return best
    }
}

private func independentPointerTapCallback(proxy: CGEventTapProxy,
                                          type: CGEventType,
                                          event: CGEvent,
                                          userInfo: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let controller = Unmanaged<IndependentPointerController>.fromOpaque(userInfo).takeUnretainedValue()
    return controller.handleTap(proxy: proxy, type: type, event: event)
}
