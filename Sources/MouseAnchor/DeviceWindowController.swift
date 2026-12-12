import AppKit

/// A window listing every pointing device with a display picker beside it.
///
/// The menubar item is the quick path, but a status item can be clipped off a
/// full menu bar — on a notched display it simply disappears — and then the app
/// has no reachable UI at all. This window is the discoverable path: it opens on
/// launch until assignments exist, and any relaunch of the app brings it back.
final class DeviceWindowController: NSObject, NSWindowDelegate {
    private final class AssignmentBox: NSObject {
        let value: DeviceAssignment
        init(_ value: DeviceAssignment) { self.value = value }
    }

    private let devices: DeviceManager
    private let displays: DisplayManager
    private let store: ConfigurationStore

    var onRequestPermission: (() -> Void)?
    var onDockVisibilityChanged: (() -> Void)?
    /// Called when the pointer overlay is switched on or off, or recoloured.
    var onOverlayChanged: (() -> Void)?
    /// Called to briefly show an oversized pointer on every display.
    var onFlashPointers: (() -> Void)?
    /// Called when experimental independent-pointer mode is switched.
    var onIndependentChanged: ((Bool) -> Void)?
    /// Whether independent mode is actually running right now.
    var isIndependentActive: () -> Bool = { false }
    /// A line to show under that checkbox when the mode is on but standing down,
    /// so a switch that deliberately does nothing yet still says so.
    var independentStatusNote: () -> String? = { nil }
    /// Reports the window opening and closing, so input handling can step aside
    /// while the user is operating these controls.
    var onVisibilityChanged: ((Bool) -> Void)?

    private var window: NSWindow?
    private let deviceRows = NSStackView()
    /// Controls per device, so state can be updated without rebuilding rows.
    private var rowControls: [String: (well: NSColorWell, popup: NSPopUpButton)] = [:]
    /// Which devices and displays the current rows were built for.
    private var rowSignature = ""
    /// True while a picker's menu is open — rows must not be rebuilt then.
    private var isPickerOpen = false
    private var refreshDeferred = false
    private let permissionLabel = NSTextField(labelWithString: "")
    private let permissionButton = NSButton()
    private let permissionRow = NSStackView()
    private let dockCheckbox = NSButton()
    private let overlayCheckbox = NSButton()
    private let independentCheckbox = NSButton()
    private let independentNote = NSTextField(labelWithString: "")
    private let confineCheckbox = NSButton()
    private let loginCheckbox = NSButton()
    private let rememberCheckbox = NSButton()

    init(devices: DeviceManager, displays: DisplayManager, store: ConfigurationStore) {
        self.devices = devices
        self.displays = displays
        self.store = store
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(pickerWillOpen(_:)),
            name: NSPopUpButton.willPopUpNotification, object: nil)
    }

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        if window == nil { buildWindow() }
        refresh()
        moveToCursorDisplay()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        onVisibilityChanged?(true)
    }

    /// Open on whichever display the cursor is on. With devices confined to a
    /// display, a window stranded on the other screen is unreachable by the
    /// device you are holding.
    private func moveToCursorDisplay() {
        guard let window,
              let cursor = CGEvent(source: nil)?.location,
              let display = displays.display(containing: cursor) else { return }
        let frame = ScreenGeometry.appKitFrame(for: display.bounds)
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: frame.midX - size.width / 2,
                                      y: frame.midY - size.height / 2))
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChanged?(false)
    }

    func refreshIfVisible() {
        guard isVisible else { return }
        // A Bluetooth mouse reconnects on its own schedule, and each event used
        // to rebuild every row — including the picker the user was in the middle
        // of choosing from, which is why selections did not stick.
        if isPickerOpen {
            refreshDeferred = true
            return
        }
        refresh()
    }

    @objc private func pickerWillOpen(_ notification: Notification) {
        isPickerOpen = true
    }

    private func pickerClosed() {
        isPickerOpen = false
        if refreshDeferred {
            refreshDeferred = false
            refreshIfVisible()
        }
    }

    // MARK: - Construction

    private func buildWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 400),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered,
                              defer: false)
        window.title = "MouseAnchor"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()

        let title = NSTextField(labelWithString: "Which display does each pointer own?")
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        let subtitle = NSTextField(labelWithString:
            "Touch a device and the cursor jumps to the display you gave it. "
          + "Unmanaged leaves the cursor alone; Ignored discards the device entirely. "
          + "The colour is that device's pointer, shown on its display and around the live cursor.")
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byWordWrapping
        subtitle.preferredMaxLayoutWidth = 560

        permissionLabel.font = .systemFont(ofSize: 11, weight: .medium)
        permissionLabel.textColor = .systemOrange
        permissionButton.title = "Open System Settings"
        permissionButton.bezelStyle = .rounded
        permissionButton.controlSize = .small
        permissionButton.target = self
        permissionButton.action = #selector(openPermissionSettings)
        permissionRow.orientation = .horizontal
        permissionRow.spacing = 10
        permissionRow.setViews([permissionLabel, permissionButton], in: .leading)

        deviceRows.orientation = .vertical
        deviceRows.alignment = .leading
        deviceRows.spacing = 8

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = deviceRows
        scroll.translatesAutoresizingMaskIntoConstraints = false
        deviceRows.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            deviceRows.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            deviceRows.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            deviceRows.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120)
        ])

        configure(confineCheckbox, "Keep each device's cursor on its own display",
                  #selector(toggleConfine(_:)))
        confineCheckbox.toolTip = "A mouse assigned to a display can no longer drag the "
            + "cursor onto a different one."
        configure(independentCheckbox,
                  "Independent pointers — every mouse moves its own (experimental)",
                  #selector(toggleIndependent(_:)))
        independentCheckbox.toolTip = "All pointers move at once. macOS has one focus, so "
            + "clicking with a device hands focus to it. Needs Accessibility."
        independentNote.font = .systemFont(ofSize: 11)
        independentNote.textColor = .secondaryLabelColor
        independentNote.isHidden = true

        configure(overlayCheckbox, "Show a coloured pointer on every display",
                  #selector(toggleOverlay(_:)))
        overlayCheckbox.toolTip = "macOS has one real cursor; the other displays show "
            + "where their device parked it."
        configure(rememberCheckbox, "Remember cursor position per display",
                  #selector(toggleRemember(_:)))
        configure(loginCheckbox, "Launch at login", #selector(toggleLogin(_:)))
        configure(dockCheckbox, "Show icon in Dock", #selector(toggleDock(_:)))
        dockCheckbox.toolTip = "Handy when the menu bar is full and the status item is hidden."

        let flashButton = NSButton(title: "Flash pointers on all displays",
                                   target: self, action: #selector(flashPointers))
        flashButton.bezelStyle = .rounded
        flashButton.controlSize = .small
        flashButton.toolTip = "Shows a big pointer on each display for a couple of seconds."

        let footer = NSTextField(labelWithString:
            "Reopening MouseAnchor from Applications always brings this window back.")
        footer.font = .systemFont(ofSize: 11)
        footer.textColor = .tertiaryLabelColor

        let stack = NSStackView(views: [title, subtitle, permissionRow, scroll,
                                        confineCheckbox, independentCheckbox, independentNote,
                                        overlayCheckbox, flashButton, rememberCheckbox,
                                        loginCheckbox, dockCheckbox, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        for view in [title, subtitle, permissionRow, confineCheckbox, independentCheckbox,
                     independentNote, overlayCheckbox, flashButton, rememberCheckbox,
                     loginCheckbox, dockCheckbox, footer] as [NSView] {
            stack.setVisibilityPriority(.mustHold, for: view)
            stack.setHuggingPriority(.defaultHigh, for: .vertical)
        }

        guard let content = window.contentView else { return }
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        self.window = window
    }

    private func configure(_ checkbox: NSButton, _ title: String, _ selector: Selector) {
        checkbox.setButtonType(.switch)
        checkbox.title = title
        checkbox.target = self
        checkbox.action = selector
    }

    // MARK: - Contents

    private func refresh() {
        let granted = InputMonitoring.state == .granted
        permissionLabel.stringValue = granted
            ? ""
            : "⚠ Input Monitoring is off, so devices can't be told apart yet."
        permissionRow.isHidden = granted

        confineCheckbox.state = store.config.confineToDisplay ? .on : .off
        independentCheckbox.state = isIndependentActive() ? .on : .off
        let note = independentStatusNote()
        independentNote.stringValue = note ?? ""
        independentNote.isHidden = note == nil
        overlayCheckbox.state = store.config.showPointerOverlay ? .on : .off
        overlayCheckbox.isEnabled = !isIndependentActive()
        rememberCheckbox.state = store.config.rememberPositionPerDisplay ? .on : .off
        dockCheckbox.state = store.config.showInDock ? .on : .off
        loginCheckbox.state = LaunchAtLogin.isEnabled ? .on : .off
        loginCheckbox.isEnabled = LaunchAtLogin.isAvailable

        let connected = devices.connectedDevices
        let remembered = devices.rememberedDisconnectedDevices

        // Rebuild only when the set changed; otherwise refresh the controls in
        // place so an open picker and the user's place in it survive.
        let signature = (connected + remembered).map { "\($0.id)|\($0.isConnected)" }.joined(separator: ",")
            + "#" + displays.displays.map(\.uuid).joined(separator: ",")
        if signature == rowSignature, !rowControls.isEmpty {
            updateRowsInPlace(connected: connected, remembered: remembered)
            return
        }
        rowSignature = signature
        rowControls.removeAll()
        deviceRows.setViews([], in: .leading)

        guard !connected.isEmpty || !remembered.isEmpty else {
            let empty = NSTextField(labelWithString: granted
                ? "No pointing devices detected yet. Move a mouse or trackpad."
                : "Devices will appear here once Input Monitoring is enabled.")
            empty.textColor = .secondaryLabelColor
            deviceRows.setViews([empty], in: .leading)
            return
        }

        var views: [NSView] = []
        for device in connected {
            views.append(row(for: device, isActive: devices.activeDeviceID == device.id))
        }
        for device in remembered {
            views.append(row(for: device, isActive: false))
        }
        deviceRows.setViews(views, in: .leading)
    }

    /// Same rows, current values.
    private func updateRowsInPlace(connected: [PointerDevice], remembered: [PointerDevice]) {
        for device in connected + remembered {
            guard let controls = rowControls[device.id] else { continue }
            controls.well.color = store.color(for: device.id).nsColor
            select(store.assignment(for: device.id), in: controls.popup)
        }
    }

    /// Points a picker at whatever the device is currently assigned to.
    private func select(_ assignment: DeviceAssignment, in popup: NSPopUpButton) {
        guard let items = popup.menu?.items else { return }
        for item in items {
            guard let box = item.representedObject as? AssignmentBox else { continue }
            if box.value == assignment {
                popup.select(item)
                return
            }
        }
    }

    private func row(for device: PointerDevice, isActive: Bool) -> NSView {
        let assignment = store.assignment(for: device.id)

        let name = NSTextField(labelWithString: device.name
            + (isActive ? "  ●" : device.isConnected ? "" : "  (not connected)"))
        name.lineBreakMode = .byTruncatingTail
        name.toolTip = device.id
        if isActive { name.font = .systemFont(ofSize: 13, weight: .semibold) }

        let well = NSColorWell()
        well.identifier = NSUserInterfaceItemIdentifier(device.id)
        well.color = store.color(for: device.id).nsColor
        well.target = self
        well.action = #selector(colorChanged(_:))
        well.colorWellStyle = .minimal
        well.toolTip = "Pointer colour for \(device.name)"

        let popup = NSPopUpButton()
        popup.identifier = NSUserInterfaceItemIdentifier(device.id)
        popup.target = self
        popup.action = #selector(assignmentChanged(_:))

        var selected: NSMenuItem?
        for display in displays.displays {
            let item = NSMenuItem(title: display.menuTitle, action: nil, keyEquivalent: "")
            item.representedObject = AssignmentBox(.display(display.uuid))
            popup.menu?.addItem(item)
            if assignment == .display(display.uuid) { selected = item }
        }
        popup.menu?.addItem(.separator())

        let unmanaged = NSMenuItem(title: "Unmanaged", action: nil, keyEquivalent: "")
        unmanaged.representedObject = AssignmentBox(.unmanaged)
        popup.menu?.addItem(unmanaged)
        if assignment == .unmanaged { selected = unmanaged }

        let ignored = NSMenuItem(title: "Ignored", action: nil, keyEquivalent: "")
        ignored.representedObject = AssignmentBox(.ignored)
        popup.menu?.addItem(ignored)
        if assignment == .ignored { selected = ignored }

        // An assignment to a display that is currently unplugged is kept, so it
        // needs to be representable in the picker.
        if selected == nil, case .display = assignment {
            let orphan = NSMenuItem(title: "Assigned display (not connected)",
                                    action: nil, keyEquivalent: "")
            orphan.representedObject = AssignmentBox(assignment)
            popup.menu?.addItem(.separator())
            popup.menu?.addItem(orphan)
            selected = orphan
        }
        if let selected { popup.select(selected) }

        rowControls[device.id] = (well: well, popup: popup)

        let row = NSStackView(views: [name, well, popup])
        row.orientation = .horizontal
        row.spacing = 12
        name.translatesAutoresizingMaskIntoConstraints = false
        popup.translatesAutoresizingMaskIntoConstraints = false
        well.translatesAutoresizingMaskIntoConstraints = false
        well.widthAnchor.constraint(equalToConstant: 34).isActive = true
        well.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let nameWidth = name.widthAnchor.constraint(equalToConstant: 250)
        nameWidth.priority = .defaultHigh
        nameWidth.isActive = true
        popup.widthAnchor.constraint(equalToConstant: 250).isActive = true
        return row
    }

    // MARK: - Actions

    @objc private func assignmentChanged(_ sender: NSPopUpButton) {
        pickerClosed()
        guard let deviceID = sender.identifier?.rawValue,
              let box = sender.selectedItem?.representedObject as? AssignmentBox else { return }
        store.setAssignment(box.value, for: deviceID)
        Log.info(.menu, "window assigned \(deviceID) -> \(box.value)")
        // Apply it now rather than waiting for the next device switch, so the
        // choice visibly does something.
        if devices.activeDeviceID == deviceID {
            NotificationCenter.default.post(name: .mouseAnchorReapplyAssignment,
                                            object: deviceID)
        }
    }

    @objc private func colorChanged(_ sender: NSColorWell) {
        guard let deviceID = sender.identifier?.rawValue else { return }
        store.setColor(PointerColor(sender.color), for: deviceID)
        onOverlayChanged?()
    }

    @objc private func flashPointers() {
        onFlashPointers?()
    }

    @objc private func toggleConfine(_ sender: NSButton) {
        store.update { $0.confineToDisplay = sender.state == .on }
        Log.info(.menu, "confine to display -> \(sender.state == .on)")
    }

    @objc private func toggleIndependent(_ sender: NSButton) {
        onIndependentChanged?(sender.state == .on)
    }

    @objc private func toggleOverlay(_ sender: NSButton) {
        store.update { $0.showPointerOverlay = sender.state == .on }
        onOverlayChanged?()
    }

    @objc private func toggleRemember(_ sender: NSButton) {
        store.update { $0.rememberPositionPerDisplay = sender.state == .on }
    }

    @objc private func toggleDock(_ sender: NSButton) {
        store.update { $0.showInDock = sender.state == .on }
        onDockVisibilityChanged?()
    }

    @objc private func toggleLogin(_ sender: NSButton) {
        do {
            try LaunchAtLogin.set(sender.state == .on)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not change launch at login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        refresh()
    }

    @objc private func openPermissionSettings() {
        onRequestPermission?()
    }
}
