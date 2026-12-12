import CoreGraphics
import Foundation

/// What a device does when it becomes the active pointer.
enum DeviceAssignment: Equatable {
    /// Warp the cursor onto this display (persistent display UUID).
    case display(String)
    /// Leave the cursor wherever it is.
    case unmanaged
    /// Hide the device and discard its input entirely.
    case ignored
}

extension DeviceAssignment: Codable {
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "unmanaged": self = .unmanaged
        case "ignored": self = .ignored
        default:
            let prefix = "display:"
            if raw.hasPrefix(prefix), raw.count > prefix.count {
                self = .display(String(raw.dropFirst(prefix.count)))
            } else {
                self = .unmanaged
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .unmanaged: try container.encode("unmanaged")
        case .ignored: try container.encode("ignored")
        case .display(let uuid): try container.encode("display:" + uuid)
        }
    }
}

/// A pointer colour, stored as plain components so config.json stays readable
/// and does not depend on an AppKit colour space surviving a round trip.
struct PointerColor: Codable, Equatable {
    var red: Double
    var green: Double
    var blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }
}

struct Configuration: Codable {
    /// HID units a device must move before it is allowed to take the cursor.
    var movementSensitivity: Int = 4
    /// Minimum seconds between two switches. Stops twitchy devices ping-ponging.
    var switchCooldown: Double = 0.12
    /// Seconds to wait after launch before opening the HID manager.
    var startupDelay: Double = 0
    /// Return to the last point used on a display instead of its centre.
    var rememberPositionPerDisplay: Bool = true
    /// Write a rotating log next to config.json.
    var fileLogging: Bool = false
    /// Also show a Dock icon. Useful when the menu bar is full and the status
    /// item ends up clipped behind the notch.
    var showInDock: Bool = false
    /// Draw a coloured pointer on every display, plus a ring around the live
    /// cursor in the active device's colour.
    var showPointerOverlay: Bool = true
    /// device ID -> chosen colour. Unset devices fall back to the palette.
    var deviceColors: [String: PointerColor] = [:]
    /// Hold each device's pointer inside the display it is assigned to, so a
    /// mouse controls its own monitor and cannot wander onto another.
    var confineToDisplay: Bool = true
    /// Experimental: every mouse drives its own pointer. Needs Accessibility.
    var independentPointers: Bool = false
    /// Multiplier on raw HID deltas in independent mode.
    var pointerSpeed: Double = 1.2
    /// Set while independent-pointer mode is actually running, cleared on a
    /// clean shutdown. Still set at launch means the last run was killed with
    /// the mode live — which is what a wedged pointer looks like from outside —
    /// so the mode is not started again by itself.
    var independentSessionOpen: Bool = false

    /// device ID -> assignment
    var assignments: [String: DeviceAssignment] = [:]
    /// device ID -> display UUID -> last cursor point on that display
    var rememberedPositions: [String: [String: CGPoint]] = [:]
    /// device ID -> last known product name, so disconnected devices stay legible
    var deviceNames: [String: String] = [:]
    /// display UUID -> hardware fingerprint, so an assignment can be recovered
    /// when a monitor reappears under a new UUID.
    var displayFingerprints: [String: String] = [:]

    init() {}

    // Hand-rolled so a config written by an older build, or one a human edited
    // and truncated, still loads with defaults for whatever is missing.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fresh = Configuration()
        movementSensitivity = try c.decodeIfPresent(Int.self, forKey: .movementSensitivity)
            ?? fresh.movementSensitivity
        switchCooldown = try c.decodeIfPresent(Double.self, forKey: .switchCooldown)
            ?? fresh.switchCooldown
        startupDelay = try c.decodeIfPresent(Double.self, forKey: .startupDelay)
            ?? fresh.startupDelay
        rememberPositionPerDisplay = try c.decodeIfPresent(Bool.self, forKey: .rememberPositionPerDisplay)
            ?? fresh.rememberPositionPerDisplay
        fileLogging = try c.decodeIfPresent(Bool.self, forKey: .fileLogging) ?? fresh.fileLogging
        showInDock = try c.decodeIfPresent(Bool.self, forKey: .showInDock) ?? fresh.showInDock
        showPointerOverlay = try c.decodeIfPresent(Bool.self, forKey: .showPointerOverlay)
            ?? fresh.showPointerOverlay
        deviceColors = try c.decodeIfPresent([String: PointerColor].self, forKey: .deviceColors) ?? [:]
        confineToDisplay = try c.decodeIfPresent(Bool.self, forKey: .confineToDisplay)
            ?? fresh.confineToDisplay
        independentPointers = try c.decodeIfPresent(Bool.self, forKey: .independentPointers)
            ?? fresh.independentPointers
        pointerSpeed = try c.decodeIfPresent(Double.self, forKey: .pointerSpeed) ?? fresh.pointerSpeed
        independentSessionOpen = try c.decodeIfPresent(Bool.self, forKey: .independentSessionOpen)
            ?? fresh.independentSessionOpen
        assignments = try c.decodeIfPresent([String: DeviceAssignment].self, forKey: .assignments) ?? [:]
        rememberedPositions = try c.decodeIfPresent([String: [String: CGPoint]].self,
                                                    forKey: .rememberedPositions) ?? [:]
        deviceNames = try c.decodeIfPresent([String: String].self, forKey: .deviceNames) ?? [:]
        displayFingerprints = try c.decodeIfPresent([String: String].self,
                                                    forKey: .displayFingerprints) ?? [:]
        clamp()
    }

    mutating func clamp() {
        movementSensitivity = max(1, min(128, movementSensitivity))
        switchCooldown = max(0, min(2, switchCooldown))
        startupDelay = max(0, min(120, startupDelay))
        pointerSpeed = max(0.2, min(4, pointerSpeed))
    }
}

/// Single owner of the on-disk configuration. Everything here runs on the main
/// thread; HID and display callbacks are scheduled on the main run loop, so
/// there is no lock to get wrong.
final class ConfigurationStore {
    static let shared = ConfigurationStore()

    static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("MouseAnchor", isDirectory: true)
    }

    let fileURL = ConfigurationStore.supportDirectory.appendingPathComponent("config.json")

    private(set) var config = Configuration()
    private var pendingSave: DispatchWorkItem?

    private init() {
        load()
    }

    func load() {
        guard let data = try? Data(contentsOf: fileURL) else {
            Log.info(.config, "no config at \(fileURL.path), using defaults")
            return
        }
        do {
            config = try JSONDecoder().decode(Configuration.self, from: data)
            Log.info(.config, "loaded config: \(config.assignments.count) assignment(s)")
        } catch {
            Log.error(.config, "config unreadable (\(error)); keeping defaults")
        }
    }

    /// Mutate and schedule a debounced write.
    func update(_ body: (inout Configuration) -> Void) {
        body(&config)
        config.clamp()
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75, execute: work)
    }

    /// Mutate and write now, not in three quarters of a second. For the state
    /// that has to survive a force quit — the debounced write does not.
    func updateNow(_ body: (inout Configuration) -> Void) {
        body(&config)
        config.clamp()
        save()
    }

    func save() {
        pendingSave?.cancel()
        pendingSave = nil
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(config).write(to: fileURL, options: .atomic)
        } catch {
            Log.error(.config, "could not write config: \(error)")
        }
    }

    // MARK: - Convenience

    func assignment(for deviceID: String) -> DeviceAssignment {
        config.assignments[deviceID] ?? .unmanaged
    }

    func setAssignment(_ assignment: DeviceAssignment, for deviceID: String) {
        update { $0.assignments[deviceID] = assignment }
    }

    func rememberedPoint(device deviceID: String, display uuid: String) -> CGPoint? {
        config.rememberedPositions[deviceID]?[uuid]
    }

    func remember(_ point: CGPoint, device deviceID: String, display uuid: String) {
        update { $0.rememberedPositions[deviceID, default: [:]][uuid] = point }
    }

    func color(for deviceID: String) -> PointerColor {
        config.deviceColors[deviceID] ?? PointerPalette.defaultColor(for: deviceID)
    }

    func setColor(_ color: PointerColor, for deviceID: String) {
        update { $0.deviceColors[deviceID] = color }
    }

    /// Called on every display refresh. Records what each connected display's
    /// UUID currently maps to, and re-points assignments whose display came back
    /// with a different UUID — which is what a replug does on some monitors.
    func reconcile(displays: [DisplayInfo]) {
        let live = Dictionary(displays.map { ($0.uuid, $0.fingerprint) },
                             uniquingKeysWith: { first, _ in first })
        var changed = false

        for (uuid, fingerprint) in live where config.displayFingerprints[uuid] != fingerprint {
            config.displayFingerprints[uuid] = fingerprint
            changed = true
        }

        let assignedUUIDs = Set(config.assignments.values.compactMap { assignment -> String? in
            guard case .display(let uuid) = assignment else { return nil }
            return uuid
        })
        for orphan in assignedUUIDs where live[orphan] == nil {
            guard let fingerprint = config.displayFingerprints[orphan],
                  let replacement = displays.first(where: { $0.fingerprint == fingerprint })
            else { continue }

            for (device, assignment) in config.assignments
            where assignment == .display(orphan) {
                config.assignments[device] = .display(replacement.uuid)
                if let remembered = config.rememberedPositions[device]?[orphan] {
                    config.rememberedPositions[device]?[replacement.uuid] = remembered
                    config.rememberedPositions[device]?.removeValue(forKey: orphan)
                }
            }
            config.displayFingerprints.removeValue(forKey: orphan)
            changed = true
            Log.info(.config, "\(replacement.name) came back as a new UUID; "
                            + "moved its assignments over")
        }

        if changed { update { _ in } }
    }

    func noteDeviceName(_ name: String, for deviceID: String) {
        guard config.deviceNames[deviceID] != name else { return }
        update { $0.deviceNames[deviceID] = name }
    }
}
