import AppKit
import IOKit.hid

/// Writes a full state snapshot next to the config, so a problem can be read off
/// disk instead of guessed at from the outside.
///
/// Covers what no external observer can see: which devices the HID layer found,
/// what the display picker would actually be populated with, which permissions
/// the process really has, and which input mode is live.
enum Diagnostics {
    static var fileURL: URL {
        ConfigurationStore.supportDirectory.appendingPathComponent("diagnostics.json")
    }

    struct Snapshot {
        var displays: [DisplayInfo]
        var devices: [PointerDevice]
        var activeDevice: String?
        var independentActive: Bool
        var independentSuspended: Bool
        var focusedDevice: String?
        var pointerPositions: [String: CGPoint]
        var confinementRunning: Bool
        var overlayGlyphs: Int
        var deviceWindowOpen: Bool
    }

    static func write(_ snapshot: Snapshot, store: ConfigurationStore) {
        var report: [String: Any] = [:]
        report["writtenAt"] = ISO8601DateFormatter().string(from: Date())
        report["version"] = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        report["bundlePath"] = Bundle.main.bundleURL.path

        report["permissions"] = [
            "inputMonitoring": accessName(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)),
            "accessibility": AXIsProcessTrusted() ? "granted" : "denied"
        ]

        report["displays"] = snapshot.displays.map { display in
            [
                "name": display.name,
                "uuid": display.uuid,
                "fingerprint": display.fingerprint,
                "bounds": "\(Int(display.bounds.minX)),\(Int(display.bounds.minY)) "
                        + "\(Int(display.bounds.width))x\(Int(display.bounds.height))",
                "isMain": display.isMain
            ]
        }

        report["devices"] = snapshot.devices.map { device -> [String: Any] in
            var entry: [String: Any] = [
                "id": device.id,
                "name": device.name,
                "hidInterfaces": device.interfaces,
                "connected": device.isConnected,
                "isActive": snapshot.activeDevice == device.id,
                "assignment": describe(store.assignment(for: device.id), in: snapshot.displays)
            ]
            if let point = snapshot.pointerPositions[device.id] {
                entry["pointerAt"] = "\(Int(point.x)),\(Int(point.y))"
            }
            // Exactly what the display picker offers for this device. If this is
            // short, the picker is the problem; if it is complete, it is not.
            entry["pickerOptions"] = snapshot.displays.map(\.menuTitle) + ["Unmanaged", "Ignored"]
            return entry
        }

        report["mode"] = [
            "independentPointers": snapshot.independentActive,
            "independentSuspended": snapshot.independentSuspended,
            "focusedDevice": snapshot.focusedDevice ?? "none",
            "confinementRunning": snapshot.confinementRunning,
            "overlayGlyphWindows": snapshot.overlayGlyphs,
            "settingsWindowOpen": snapshot.deviceWindowOpen
        ]

        report["settings"] = [
            "confineToDisplay": store.config.confineToDisplay,
            "independentPointers": store.config.independentPointers,
            "showPointerOverlay": store.config.showPointerOverlay,
            "rememberPositionPerDisplay": store.config.rememberPositionPerDisplay,
            "movementSensitivity": store.config.movementSensitivity,
            "switchCooldown": store.config.switchCooldown,
            "pointerSpeed": store.config.pointerSpeed,
            "showInDock": store.config.showInDock
        ]

        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: report,
                                                  options: [.prettyPrinted, .sortedKeys])
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Log.error(.app, "could not write diagnostics: \(error)")
        }
    }

    private static func accessName(_ access: IOHIDAccessType) -> String {
        switch access {
        case kIOHIDAccessTypeGranted: return "granted"
        case kIOHIDAccessTypeDenied: return "denied"
        default: return "unknown"
        }
    }

    private static func describe(_ assignment: DeviceAssignment,
                                 in displays: [DisplayInfo]) -> String {
        switch assignment {
        case .unmanaged: return "unmanaged"
        case .ignored: return "ignored"
        case .display(let uuid):
            if let display = displays.first(where: { $0.uuid == uuid }) {
                return "display:\(display.name)"
            }
            return "display:\(uuid) (NOT CONNECTED)"
        }
    }
}
