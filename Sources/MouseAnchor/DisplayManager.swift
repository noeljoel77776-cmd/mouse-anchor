import AppKit
import CoreGraphics

struct DisplayInfo: Equatable {
    let id: CGDirectDisplayID
    /// What assignments are keyed on — but not as stable as Apple documents it:
    /// some monitors come back from a replug with a different UUID, which is why
    /// `fingerprint` exists to recover the assignment.
    let uuid: String
    /// Vendor, model, serial and physical size. Survives a replug on hardware
    /// whose UUID does not.
    let fingerprint: String
    let name: String
    /// CoreGraphics coordinates: origin top-left, y increasing downward.
    let bounds: CGRect
    let isMain: Bool

    var menuTitle: String {
        "\(name) — \(Int(bounds.width))×\(Int(bounds.height))"
    }
}

/// Enumerates active displays and republishes the list on hot-plug, resolution
/// change or rearrangement.
final class DisplayManager {
    private(set) var displays: [DisplayInfo] = []
    var onChange: (() -> Void)?

    private var refreshPending = false

    init() {
        refresh()
        CGDisplayRegisterReconfigurationCallback(displayReconfigured,
                                                Unmanaged.passUnretained(self).toOpaque())
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
    }

    deinit {
        CGDisplayRemoveReconfigurationCallback(displayReconfigured,
                                              Unmanaged.passUnretained(self).toOpaque())
    }

    // MARK: - Lookup

    func display(uuid: String) -> DisplayInfo? {
        displays.first { $0.uuid == uuid }
    }

    func display(containing point: CGPoint) -> DisplayInfo? {
        displays.first { $0.bounds.contains(point) }
    }

    var main: DisplayInfo? {
        displays.first { $0.isMain } ?? displays.first
    }

    // MARK: - Enumeration

    func refresh() {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            displays = []
            return
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
            displays = []
            return
        }

        let names = screenNames()
        displays = ids.prefix(Int(count)).map { id in
            DisplayInfo(id: id,
                        uuid: Self.persistentUUID(for: id),
                        fingerprint: Self.fingerprint(for: id),
                        name: names[id] ?? "Display \(id)",
                        bounds: CGDisplayBounds(id),
                        isMain: CGDisplayIsMain(id) != 0)
        }
        Log.info(.display, "displays: " + displays.map { "\($0.name) \($0.bounds)" }.joined(separator: ", "))
        // Recover assignments whose display came back with a new UUID.
        ConfigurationStore.shared.reconcile(displays: displays)
    }

    /// AppKit is only consulted for the human-readable name. Every coordinate in
    /// this app stays in CoreGraphics space.
    private func screenNames() -> [CGDirectDisplayID: String] {
        var result: [CGDirectDisplayID: String] = [:]
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[key] as? NSNumber else { continue }
            result[CGDirectDisplayID(number.uint32Value)] = screen.localizedName
        }
        return result
    }

    /// Identifies the physical panel rather than this particular connection.
    static func fingerprint(for id: CGDirectDisplayID) -> String {
        let size = CGDisplayScreenSize(id)
        return String(format: "%08x:%08x:%08x:%.0fx%.0f:%d",
                      CGDisplayVendorNumber(id),
                      CGDisplayModelNumber(id),
                      CGDisplaySerialNumber(id),
                      size.width, size.height,
                      CGDisplayIsBuiltin(id) != 0 ? 1 : 0)
    }

    static func persistentUUID(for id: CGDirectDisplayID) -> String {
        guard let ref = CGDisplayCreateUUIDFromDisplayID(id) else {
            // Fall back to the volatile display ID rather than dropping the
            // display; an assignment that only survives this boot beats none.
            return "displayid:\(id)"
        }
        let uuid = ref.takeRetainedValue()
        guard let string = CFUUIDCreateString(nil, uuid) as String? else {
            return "displayid:\(id)"
        }
        return string
    }

    // MARK: - Change notifications

    @objc private func screenParametersChanged() {
        scheduleRefresh()
    }

    fileprivate func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        // Coalesce the burst of callbacks a single hot-plug produces, and give
        // the window server time to settle before reading bounds.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            let before = self.displays
            self.refresh()
            if before != self.displays { self.onChange?() }
        }
    }
}

private func displayReconfigured(display: CGDirectDisplayID,
                                 flags: CGDisplayChangeSummaryFlags,
                                 userInfo: UnsafeMutableRawPointer?) {
    guard let userInfo else { return }
    // Ignore the "about to reconfigure" half of every pair.
    guard !flags.contains(.beginConfigurationFlag) else { return }
    let manager = Unmanaged<DisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.main.async { manager.scheduleRefresh() }
}
