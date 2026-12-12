import AppKit
import IOKit.hid

/// Input Monitoring is the only privilege this app asks for. Notably *not*
/// Accessibility: no CGEventTap is ever installed.
enum InputMonitoring {
    enum State: Equatable { case granted, denied, unknown }

    static var state: State {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: return .granted
        case kIOHIDAccessTypeDenied: return .denied
        default: return .unknown
        }
    }

    @discardableResult
    static func request() -> Bool {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    static func openSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let store = ConfigurationStore.shared
    private let displays = DisplayManager()
    private lazy var devices = DeviceManager(store: store)
    private lazy var cursor = CursorController(displays: displays, store: store)
    private var menu: StatusMenuController?
    private lazy var deviceWindow = DeviceWindowController(devices: devices,
                                                           displays: displays,
                                                           store: store)
    private lazy var overlay = PointerOverlayController(devices: devices,
                                                        displays: displays,
                                                        store: store)
    private lazy var independent = IndependentPointerController(devices: devices,
                                                                displays: displays,
                                                                store: store)

    private var permissionPoll: Timer?
    private var accessibilityPoll: Timer?
    private var deviceWindowIsOpen = false
    private var diagnosticsTimer: Timer?
    private var permissionAlertShown = false
    private var wakeWork: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.fileLoggingEnabled = store.config.fileLogging
        Log.info(.app, "MouseAnchor starting from \(Bundle.main.bundleURL.path)")

        devices.onActiveDeviceChanged = { [weak self] current, previous in
            guard let self else { return }
            // In independent mode every device owns its own pointer, so the
            // switch-the-single-cursor behaviour would fight it.
            guard !self.independent.isActive else { return }
            self.cursor.handleActivation(deviceID: current, previous: previous)
        }

        cursor.activeDevice = { [weak self] in self?.devices.activeDeviceID }
        cursor.isSupersededByIndependentMode = { [weak self] in
            self?.independent.isActive ?? false
        }
        cursor.isConfinementSuspended = { [weak self] in self?.deviceWindowIsOpen ?? false }
        cursor.startConfinement()
        overlay.isSuppressed = { [weak self] in self?.independent.isActive ?? false }
        startDiagnostics()

        devices.onDevicesChanged = { [weak self] in
            self?.applyDefaultAssignments()
            self?.deviceWindow.refreshIfVisible()
        }

        displays.onChange = { [weak self] in
            guard let self else { return }
            Log.info(.display, "display configuration changed; \(self.displays.displays.count) active")
            self.deviceWindow.refreshIfVisible()
            self.overlay.refresh()
        }

        deviceWindow.onRequestPermission = { [weak self] in self?.promptForPermission(force: true) }
        deviceWindow.onDockVisibilityChanged = { [weak self] in self?.applyDockVisibility() }
        deviceWindow.onVisibilityChanged = { [weak self] visible in
            guard let self else { return }
            self.deviceWindowIsOpen = visible
            // While these controls are on screen they must respond to ordinary
            // hardware clicks, so synthesised input steps aside.
            if visible {
                self.independent.suspend()
            } else if self.independent.isSuspended {
                // Through the normal start path, not straight into enable():
                // that way a missing Accessibility grant prompts and polls
                // instead of the mode quietly failing to come back.
                self.setIndependentPointers(true)
            }
        }
        deviceWindow.onOverlayChanged = { [weak self] in self?.overlay.applyPreference() }
        deviceWindow.onFlashPointers = { [weak self] in self?.overlay.flash() }
        deviceWindow.onIndependentChanged = { [weak self] wanted in
            self?.setIndependentPointers(wanted)
        }
        deviceWindow.isIndependentActive = { [weak self] in
            guard let self else { return false }
            return self.independent.isActive || self.independent.isSuspended
        }
        independent.onStateChanged = { [weak self] in
            guard let self else { return }
            self.overlay.applyPreference()
            self.deviceWindow.refreshIfVisible()
        }
        deviceWindow.independentStatusNote = { [weak self] in
            guard let self, !self.independent.isActive, self.independent.isSuspended else {
                return nil
            }
            if !self.independent.hasAccessibility {
                return "⚠ Waiting on Accessibility — add MouseAnchor under Privacy & "
                     + "Security → Accessibility. It starts as soon as the grant lands."
            }
            return "Paused while this window is open — starts when you close it."
        }

        applyDockVisibility()

        menu = StatusMenuController(devices: devices, displays: displays, store: store)
        menu?.onRequestPermission = { [weak self] in self?.promptForPermission(force: true) }
        menu?.onDockVisibilityChanged = { [weak self] in self?.applyDockVisibility() }
        menu?.onOpenWindow = { [weak self] in self?.deviceWindow.show() }
        menu?.onFlashPointers = { [weak self] in self?.overlay.flash() }
        menu?.onIndependentChanged = { [weak self] wanted in
            self?.setIndependentPointers(wanted)
        }
        menu?.isIndependentActive = { [weak self] in
            guard let self else { return false }
            return self.independent.isActive || self.independent.isSuspended
        }
        menu?.onOverlayChanged = { [weak self] in
            self?.overlay.applyPreference()
            self?.deviceWindow.refreshIfVisible()
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(reapplyAssignment(_:)),
            name: .mouseAnchorReapplyAssignment, object: nil)

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(willSleep),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(didWake),
                              name: NSWorkspace.didWakeNotification, object: nil)

        overlay.applyPreference()

        if store.config.independentPointers {
            if store.config.independentSessionOpen {
                // The last run was killed with the mode live. From the outside
                // that is what a wedged pointer looks like, and coming straight
                // back up in the same mode repeats it with no way out but
                // another force quit, so it waits to be switched on again.
                Log.error(.app, "independent pointers were live when MouseAnchor last exited "
                              + "unexpectedly; leaving them off")
                store.updateNow {
                    $0.independentPointers = false
                    $0.independentSessionOpen = false
                }
            } else {
                // Devices need a moment to enumerate before pointers can be seeded.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    self?.setIndependentPointers(true)
                }
            }
        }

        if store.config.showPointerOverlay && !store.config.independentPointers {
            // Startup self-test: shows each display's pointer, large, for a
            // couple of seconds. Removes any doubt about whether the overlay is
            // running and which monitor is which.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.overlay.flash()
            }
        }

        if store.config.assignments.isEmpty {
            // Nothing configured yet: an invisible menubar-only app looks like
            // an app that failed to launch.
            deviceWindow.show()
        }

        let delay = store.config.startupDelay
        if delay > 0 {
            Log.info(.app, "startup delay \(delay)s")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.startMonitoring()
            }
        } else {
            startMonitoring()
        }
    }

    /// Launching MouseAnchor again while it is already running — a double-click
    /// in Finder, `open -a`, Spotlight — lands here. A menubar-only app would
    /// normally do nothing visible, which reads as "it didn't start". Show the
    /// menu instead; this is also the way in when the status item is clipped off
    /// a full menu bar.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows: Bool) -> Bool {
        Log.info(.app, "reopen requested; showing device window")
        deviceWindow.show()
        return false
    }

    private func applyDockVisibility() {
        let wanted: NSApplication.ActivationPolicy = store.config.showInDock ? .regular : .accessory
        guard NSApp.activationPolicy() != wanted else { return }
        NSApp.setActivationPolicy(wanted)
        Log.info(.app, "activation policy -> \(store.config.showInDock ? "regular" : "accessory")")
    }

    /// A device nobody has assigned yet gets the obvious display: a built-in
    /// trackpad goes to the built-in screen, and an external mouse goes to the
    /// external one when there is exactly one. Explicit choices, including
    /// Unmanaged and Ignored, are never touched.
    private func applyDefaultAssignments() {
        let builtInDisplay = displays.displays.first { $0.isMain && $0.id == CGMainDisplayID() }
            ?? displays.displays.first
        let externals = displays.displays.filter { CGDisplayIsBuiltin($0.id) == 0 }

        for device in devices.connectedDevices where store.config.assignments[device.id] == nil {
            let target: DisplayInfo?
            if device.isBuiltIn {
                target = displays.displays.first { CGDisplayIsBuiltin($0.id) != 0 } ?? builtInDisplay
            } else {
                target = externals.count == 1 ? externals.first : nil
            }
            guard let target else { continue }
            store.setAssignment(.display(target.uuid), for: device.id)
            Log.info(.config, "defaulted \(device.name) to \(target.name)")
        }
    }

    /// A snapshot on disk, refreshed periodically, so the app's actual state can
    /// be read rather than inferred.
    private func startDiagnostics() {
        writeDiagnostics()
        let timer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            self?.writeDiagnostics()
        }
        RunLoop.main.add(timer, forMode: .common)
        diagnosticsTimer = timer
    }

    private func writeDiagnostics() {
        let snapshot = Diagnostics.Snapshot(
            displays: displays.displays,
            devices: devices.connectedDevices + devices.rememberedDisconnectedDevices,
            activeDevice: devices.activeDeviceID,
            independentActive: independent.isActive,
            independentSuspended: independent.isSuspended,
            focusedDevice: independent.currentFocusedDevice,
            pointerPositions: independent.currentPointerPositions,
            confinementRunning: cursor.isConfinementRunning,
            overlayGlyphs: overlay.glyphWindowCount,
            deviceWindowOpen: deviceWindowIsOpen)
        Diagnostics.write(snapshot, store: store)
    }

    /// Independent mode owns an event tap and draws the pointers itself; the
    /// parked overlay is the one-cursor presentation, so only one of them runs.
    private func setIndependentPointers(_ wanted: Bool, prompt: Bool = true) {
        guard wanted else {
            accessibilityPoll?.invalidate()
            accessibilityPoll = nil
            independent.disable()
            store.update { $0.independentPointers = false }
            overlay.applyPreference()
            deviceWindow.refreshIfVisible()
            return
        }

        store.update { $0.independentPointers = true }

        // Switching it on from the settings window used to start the tap right
        // there, which takes the mouse away from the very controls being
        // operated: the window stops answering the device in your hand and the
        // only way out is force-quitting the app. The mode is armed instead and
        // starts when the window closes, which is the same rule that suspends it
        // when the window opens.
        if deviceWindowIsOpen {
            independent.armForResume()
            // Arming is not a reason to skip the permission check: the grant is
            // what the mode is actually waiting on, and saying nothing here is
            // how "starts when you close this window" turned into silence.
            if !independent.hasAccessibility {
                pollForAccessibility()
                if prompt { promptForAccessibility() }
            }
            deviceWindow.refreshIfVisible()
            return
        }

        if independent.enable() {
            accessibilityPoll?.invalidate()
            accessibilityPoll = nil
        } else {
            // Keep the preference on and wait for the grant, so the mode starts
            // by itself instead of asking the user to toggle twice.
            overlay.applyPreference()
            pollForAccessibility()
            if prompt { promptForAccessibility() }
        }
        deviceWindow.refreshIfVisible()
    }

    private func pollForAccessibility() {
        guard accessibilityPoll == nil else { return }
        accessibilityPoll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            guard self.store.config.independentPointers else {
                timer.invalidate()
                self.accessibilityPoll = nil
                return
            }
            guard self.independent.hasAccessibility else { return }
            timer.invalidate()
            self.accessibilityPoll = nil
            Log.info(.app, "Accessibility granted; starting independent pointers")
            if self.deviceWindowIsOpen {
                self.independent.armForResume()
            } else {
                _ = self.independent.enable()
            }
            self.deviceWindow.refreshIfVisible()
        }
    }

    private func promptForAccessibility() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Independent pointers need Accessibility"
        alert.informativeText = "To give every mouse its own pointer, MouseAnchor intercepts mouse events "
            + "before they reach the single system cursor. That needs Accessibility.\n\n"
            + "Enable MouseAnchor under Privacy & Security → Accessibility, then switch "
            + "independent pointers on again.\n\n"
            + "What this mode can and cannot do: every pointer moves at once, and each "
            + "can click where it points. But macOS has one focus, so clicking with a "
            + "device hands focus to it, and a drag belongs to the focused pointer until "
            + "it ends."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            independent.requestAccessibility()
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            if let url { NSWorkspace.shared.open(url) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        independent.disable()
        overlay.stop()
        devices.stop()
        store.save()
    }

    // MARK: - Permission gate

    private func startMonitoring() {
        switch InputMonitoring.state {
        case .granted:
            devices.start()
        case .unknown:
            // First run: this is what raises the system prompt. It returns
            // false while the user is still deciding, so fall through to
            // polling either way.
            if InputMonitoring.request() {
                devices.start()
            } else {
                // The system's own prompt is already on screen; stacking our
                // explanation on top of it just buries the button that matters.
                pollForPermission()
            }
        case .denied:
            Log.error(.app, "Input Monitoring denied")
            pollForPermission()
            promptForPermission(force: false)
        }
    }

    private func pollForPermission() {
        guard permissionPoll == nil else { return }
        permissionPoll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] timer in
            guard let self else {
                timer.invalidate()
                return
            }
            guard InputMonitoring.state == .granted else { return }
            timer.invalidate()
            self.permissionPoll = nil
            Log.info(.app, "Input Monitoring granted")
            self.devices.start()
            self.deviceWindow.refreshIfVisible()
        }
    }

    private func promptForPermission(force: Bool) {
        if force {
            InputMonitoring.openSettings()
            pollForPermission()
            return
        }
        guard !permissionAlertShown else { return }
        permissionAlertShown = true

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "MouseAnchor needs Input Monitoring"
        alert.informativeText = """
            To tell your mice and trackpads apart, MouseAnchor reads movement \
            from pointing devices. Enable MouseAnchor under Privacy & Security → \
            Input Monitoring, then it starts working immediately.

            It does not request Accessibility, so it cannot see your keyboard \
            input or what any app is showing.
            """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            InputMonitoring.openSettings()
        }
    }

    // MARK: - Reacting to changes

    @objc private func reapplyAssignment(_ notification: Notification) {
        guard let deviceID = notification.object as? String else { return }
        cursor.handleActivation(deviceID: deviceID, previous: nil)
    }

    @objc private func willSleep() {
        Log.info(.app, "system sleeping")
        store.save()
        // Before the overlay, not after: disabling the mode hands the overlay
        // back its turn, which would undo the stop below.
        independent.disable()
        devices.stop()
        overlay.stop()
        cursor.stopConfinement()
    }

    @objc private func didWake() {
        Log.info(.app, "system woke")
        wakeWork?.cancel()
        // USB and Bluetooth pointers are still re-enumerating for a second or
        // two after wake; opening the manager too early finds nothing.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.displays.refresh()
            self.startMonitoring()
            self.cursor.startConfinement()
            // Sleep took the tap and the pointers with it. Without this the mode
            // stayed off for the rest of the session — one cursor again, with
            // the preference still saying otherwise — until it was toggled by
            // hand. No prompt on this path: waking up is not the moment for a
            // modal about permissions.
            if self.store.config.independentPointers {
                self.setIndependentPointers(true, prompt: false)
            } else {
                self.overlay.applyPreference()
            }
        }
        wakeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
    }
}
