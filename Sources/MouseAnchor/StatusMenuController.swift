import AppKit

/// The menubar item. The menu is thrown away and rebuilt on every open, which
/// keeps it honest about hot-plugged devices and displays without any
/// invalidation logic.
final class StatusMenuController: NSObject, NSMenuDelegate {
    private final class AssignAction: NSObject {
        let deviceID: String
        let assignment: DeviceAssignment
        init(_ deviceID: String, _ assignment: DeviceAssignment) {
            self.deviceID = deviceID
            self.assignment = assignment
        }
    }

    private let statusItem: NSStatusItem
    private let devices: DeviceManager
    private let displays: DisplayManager
    private let store: ConfigurationStore

    /// Called when the user asks for the permission pane from the menu.
    var onRequestPermission: (() -> Void)?
    /// Called after the Dock-icon preference is flipped.
    var onDockVisibilityChanged: (() -> Void)?
    /// Called when the user picks the device window from the menu.
    var onOpenWindow: (() -> Void)?
    /// Called when the pointer overlay preference is flipped.
    var onOverlayChanged: (() -> Void)?
    /// Called to briefly show an oversized pointer on every display.
    var onFlashPointers: (() -> Void)?
    /// Called when experimental independent-pointer mode is switched.
    var onIndependentChanged: ((Bool) -> Void)?
    var isIndependentActive: () -> Bool = { false }

    init(devices: DeviceManager, displays: DisplayManager, store: ConfigurationStore) {
        self.devices = devices
        self.displays = displays
        self.store = store
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "MouseAnchorStatusItem"
        super.init()

        if let button = statusItem.button {
            let configuration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            let image = (NSImage(systemSymbolName: "computermouse.fill",
                                accessibilityDescription: "MouseAnchor")
                ?? NSImage(systemSymbolName: "cursorarrow.click.2",
                           accessibilityDescription: "MouseAnchor"))?
                .withSymbolConfiguration(configuration)
            image?.isTemplate = true
            button.image = image
            // A status item with no image would be invisible and unclickable.
            if image == nil { button.title = "MA" }
            button.imagePosition = .imageOnly
            button.toolTip = "MouseAnchor"
        }

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
    }

    // MARK: - Reachability

    /// Escape hatch for a menu bar with no room left: pops the same menu at the
    /// pointer. Wired to app re-activation, so double-clicking MouseAnchor in
    /// Finder always gets you here even when the status item is clipped.
    func popUpMenuAtPointer() {
        let transient = NSMenu()
        transient.autoenablesItems = false
        menuNeedsUpdate(transient)
        NSApp.activate(ignoringOtherApps: true)
        transient.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    // MARK: - Build

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        menu.addItem(header("MouseAnchor" + (version.map { " \($0)" } ?? "")))

        if InputMonitoring.state != .granted {
            menu.addItem(header("⚠ Input Monitoring not granted"))
            menu.addItem(action("Open Privacy & Security…", #selector(openPrivacySettings)))
        }

        menu.addItem(.separator())
        menu.addItem(action("Assign devices…", #selector(openWindow), key: ","))
        menu.addItem(action("Flash pointers on all displays", #selector(flashPointers)))
        menu.addItem(.separator())

        let connected = devices.connectedDevices
        if connected.isEmpty {
            menu.addItem(header(devices.isRunning ? "No pointing devices detected"
                                                  : "Not monitoring devices"))
        } else {
            for device in connected {
                menu.addItem(item(for: device, isActive: devices.activeDeviceID == device.id))
            }
        }

        let remembered = devices.rememberedDisconnectedDevices
        if !remembered.isEmpty {
            menu.addItem(.separator())
            menu.addItem(header("Not connected"))
            for device in remembered {
                menu.addItem(item(for: device, isActive: false))
            }
        }

        menu.addItem(.separator())
        menu.addItem(settingsItem())
        menu.addItem(action("Reveal config.json in Finder", #selector(revealConfig)))
        menu.addItem(action("Reveal diagnostics in Finder", #selector(revealDiagnostics)))
        menu.addItem(.separator())
        menu.addItem(action("Quit MouseAnchor", #selector(quit), key: "q"))
    }

    private func item(for device: PointerDevice, isActive: Bool) -> NSMenuItem {
        let assignment = store.assignment(for: device.id)
        let title = device.name + (isActive ? "  ●" : "")
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.isEnabled = true

        let submenu = NSMenu()
        submenu.autoenablesItems = false

        if case .display(let uuid) = assignment, displays.display(uuid: uuid) == nil {
            submenu.addItem(header("⚠ Assigned display not connected"))
            submenu.addItem(.separator())
        }

        for display in displays.displays {
            let entry = action(display.menuTitle, #selector(assign(_:)))
            entry.representedObject = AssignAction(device.id, .display(display.uuid))
            entry.state = (assignment == .display(display.uuid)) ? .on : .off
            submenu.addItem(entry)
        }

        submenu.addItem(.separator())

        let unmanaged = action("Unmanaged", #selector(assign(_:)))
        unmanaged.representedObject = AssignAction(device.id, .unmanaged)
        unmanaged.state = assignment == .unmanaged ? .on : .off
        unmanaged.toolTip = "Leave the cursor wherever it is when this device is used."
        submenu.addItem(unmanaged)

        let ignored = action("Ignored", #selector(assign(_:)))
        ignored.representedObject = AssignAction(device.id, .ignored)
        ignored.state = assignment == .ignored ? .on : .off
        ignored.toolTip = "Discard this device's input entirely."
        submenu.addItem(ignored)

        submenu.addItem(.separator())
        submenu.addItem(header(device.id))

        parent.submenu = submenu
        return parent
    }

    private func settingsItem() -> NSMenuItem {
        let parent = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let sensitivity = NSMenuItem(title: "Movement sensitivity", action: nil, keyEquivalent: "")
        let sensitivityMenu = NSMenu()
        sensitivityMenu.autoenablesItems = false
        for value in [1, 2, 4, 8, 16, 32] {
            let entry = action(value == 4 ? "\(value)  (default)" : "\(value)",
                               #selector(setSensitivity(_:)))
            entry.representedObject = NSNumber(value: value)
            entry.state = store.config.movementSensitivity == value ? .on : .off
            sensitivityMenu.addItem(entry)
        }
        sensitivity.submenu = sensitivityMenu
        submenu.addItem(sensitivity)

        let delay = NSMenuItem(title: "Startup delay", action: nil, keyEquivalent: "")
        let delayMenu = NSMenu()
        delayMenu.autoenablesItems = false
        for value in [0.0, 2.0, 5.0, 10.0, 20.0] {
            let entry = action(value == 0 ? "None" : "\(Int(value)) seconds",
                               #selector(setStartupDelay(_:)))
            entry.representedObject = NSNumber(value: value)
            entry.state = abs(store.config.startupDelay - value) < 0.01 ? .on : .off
            delayMenu.addItem(entry)
        }
        delay.submenu = delayMenu
        delay.toolTip = "Wait before opening the HID manager, for devices that enumerate slowly at login."
        submenu.addItem(delay)

        submenu.addItem(.separator())

        let confine = action("Keep each cursor on its own display", #selector(toggleConfine))
        confine.state = store.config.confineToDisplay ? .on : .off
        confine.toolTip = "Each monitor answers only to the device assigned to it."
        submenu.addItem(confine)

        let independent = action("Independent pointers (experimental)",
                                #selector(toggleIndependent))
        independent.state = isIndependentActive() ? .on : .off
        independent.toolTip = "Every mouse moves its own pointer. Clicking hands focus over."
        submenu.addItem(independent)

        let overlay = action("Coloured pointer on every display", #selector(toggleOverlay))
        overlay.state = store.config.showPointerOverlay ? .on : .off
        overlay.toolTip = "Pick each device's colour in the Assign devices window."
        submenu.addItem(overlay)

        let remember = action("Remember position per display", #selector(toggleRememberPosition))
        remember.state = store.config.rememberPositionPerDisplay ? .on : .off
        submenu.addItem(remember)

        let login = action("Launch at login", #selector(toggleLaunchAtLogin))
        if LaunchAtLogin.isAvailable {
            login.state = LaunchAtLogin.isEnabled ? .on : .off
            if LaunchAtLogin.requiresApproval {
                login.toolTip = "Approve MouseAnchor in System Settings → General → Login Items."
            }
        } else {
            login.isEnabled = false
            login.toolTip = "Only available when running from /Applications/MouseAnchor.app."
        }
        submenu.addItem(login)

        let dock = action("Show icon in Dock", #selector(toggleDockIcon))
        dock.state = store.config.showInDock ? .on : .off
        dock.toolTip = "Adds a Dock icon; clicking it opens this menu at the pointer."
        submenu.addItem(dock)

        let logging = action("Write debug log", #selector(toggleFileLogging))
        logging.state = store.config.fileLogging ? .on : .off
        logging.toolTip = Log.fileURL.path
        submenu.addItem(logging)

        parent.submenu = submenu
        return parent
    }

    // MARK: - Item helpers

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        item.isEnabled = true
        return item
    }

    // MARK: - Actions

    @objc private func assign(_ sender: NSMenuItem) {
        guard let action = sender.representedObject as? AssignAction else { return }
        store.setAssignment(action.assignment, for: action.deviceID)
        Log.info(.menu, "assigned \(action.deviceID) -> \(action.assignment)")
        // Acting immediately means the user sees the effect of the choice they
        // just made instead of having to nudge the mouse first.
        if devices.activeDeviceID == action.deviceID {
            NotificationCenter.default.post(name: .mouseAnchorReapplyAssignment,
                                            object: action.deviceID)
        }
    }

    @objc private func setSensitivity(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.intValue else { return }
        store.update { $0.movementSensitivity = value }
    }

    @objc private func setStartupDelay(_ sender: NSMenuItem) {
        guard let value = (sender.representedObject as? NSNumber)?.doubleValue else { return }
        store.update { $0.startupDelay = value }
    }

    @objc private func flashPointers() {
        onFlashPointers?()
    }

    @objc private func toggleConfine() {
        store.update { $0.confineToDisplay.toggle() }
    }

    @objc private func toggleIndependent() {
        onIndependentChanged?(!isIndependentActive())
    }

    @objc private func toggleOverlay() {
        store.update { $0.showPointerOverlay.toggle() }
        onOverlayChanged?()
    }

    @objc private func toggleRememberPosition() {
        store.update { $0.rememberPositionPerDisplay.toggle() }
    }

    @objc private func openWindow() {
        onOpenWindow?()
    }

    @objc private func toggleDockIcon() {
        store.update { $0.showInDock.toggle() }
        onDockVisibilityChanged?()
    }

    @objc private func toggleFileLogging() {
        store.update { $0.fileLogging.toggle() }
        Log.fileLoggingEnabled = store.config.fileLogging
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            try LaunchAtLogin.set(!LaunchAtLogin.isEnabled)
        } catch {
            present(title: "Could not change launch at login",
                    message: "\(error.localizedDescription)\n\nIf macOS is asking for approval, "
                           + "enable MouseAnchor in System Settings → General → Login Items.")
        }
    }

    @objc private func revealConfig() {
        let url = store.fileURL
        if !FileManager.default.fileExists(atPath: url.path) { store.save() }
        NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
    }

    @objc private func revealDiagnostics() {
        let url = Diagnostics.fileURL
        NSWorkspace.shared.selectFile(url.path,
                                      inFileViewerRootedAtPath: url.deletingLastPathComponent().path)
    }

    @objc private func openPrivacySettings() {
        onRequestPermission?()
    }

    @objc private func quit() {
        store.save()
        NSApp.terminate(nil)
    }

    private func present(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

extension Notification.Name {
    static let mouseAnchorReapplyAssignment = Notification.Name("MouseAnchorReapplyAssignment")
}
