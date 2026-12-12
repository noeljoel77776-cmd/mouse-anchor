import Foundation
import IOKit
import IOKit.hid

/// One physical pointing device, folded together from however many HID
/// interfaces it publishes.
struct PointerDevice {
    let id: String
    var name: String
    var interfaces: Int
    var isConnected: Bool = true
    /// A built-in trackpad belongs to the built-in display; used for defaults.
    var isBuiltIn: Bool = false
}

/// Opens IOHIDManager over the Mouse/Pointer usage pages and decides which
/// device the human is currently touching.
///
/// Everything runs on the main run loop, which is where the HID callbacks are
/// scheduled, so no synchronisation is needed.
final class DeviceManager {
    private let store: ConfigurationStore

    private(set) var devices: [String: PointerDevice] = [:]
    private(set) var activeDeviceID: String?
    private(set) var isRunning = false

    var onDevicesChanged: (() -> Void)?
    var onActiveDeviceChanged: ((String, String?) -> Void)?
    /// Raw movement, per device, in HID units. Independent-pointer mode moves
    /// each device's own pointer from this instead of the system cursor.
    var onDeviceMoved: ((String, Int, Int) -> Void)?
    /// Button usage plus whether it went down. Usage 1 is left, 2 is right.
    var onDeviceButton: ((String, Int, Bool) -> Void)?
    var onDeviceScrolled: ((String, Int) -> Void)?

    private var manager: IOHIDManager?
    /// IOHIDDevice pointer -> device ID. Recomputing identity from CF properties
    /// on every HID report would be wasteful at 1000 Hz.
    private var identityCache: [UInt: String] = [:]
    private var movement: [String: Int] = [:]
    private var lastSwitch: CFAbsoluteTime = 0

    init(store: ConfigurationStore) {
        self.store = store
    }

    // MARK: - Lifecycle

    func start() {
        guard !isRunning else { return }
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = manager

        let matching: [[String: Any]] = [
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
             kIOHIDDeviceUsageKey: kHIDUsage_GD_Mouse],
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop,
             kIOHIDDeviceUsageKey: kHIDUsage_GD_Pointer]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, deviceMatched, context)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, deviceRemoved, context)
        IOHIDManagerRegisterInputValueCallback(manager, inputValueReceived, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        let result = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            Log.error(.device, String(format: "IOHIDManagerOpen failed: 0x%08x", result))
            stop()
            return
        }
        isRunning = true
        Log.info(.device, "HID manager open")
        onDevicesChanged?()
    }

    func stop() {
        guard let manager else {
            isRunning = false
            return
        }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
        isRunning = false
        identityCache.removeAll()
        movement.removeAll()
        devices.removeAll()
        activeDeviceID = nil
        Log.info(.device, "HID manager closed")
        onDevicesChanged?()
    }

    /// Devices re-enumerate after a sleep/wake cycle; the cleanest response is a
    /// full reopen rather than trying to reconcile stale references.
    func restart() {
        Log.info(.device, "restarting HID manager")
        stop()
        start()
    }

    // MARK: - Device bookkeeping

    fileprivate func add(_ device: IOHIDDevice) {
        guard let id = identity(for: device) else { return }
        let name = Self.productName(device) ?? id
        if var existing = devices[id] {
            existing.interfaces += 1
            existing.isConnected = true
            if existing.name == existing.id { existing.name = name }
            devices[id] = existing
        } else {
            let builtIn = (IOHIDDeviceGetProperty(device, kIOHIDBuiltInKey as CFString) as? NSNumber)?
                .boolValue ?? false
            devices[id] = PointerDevice(id: id, name: name, interfaces: 1, isBuiltIn: builtIn)
            Log.info(.device, "connected \(name) [\(id)]\(builtIn ? " (built in)" : "")")
        }
        store.noteDeviceName(name, for: id)
        onDevicesChanged?()
    }

    fileprivate func remove(_ device: IOHIDDevice) {
        let key = Self.cacheKey(device)
        let id = identityCache[key] ?? identity(for: device)
        identityCache.removeValue(forKey: key)
        guard let id, var existing = devices[id] else { return }
        existing.interfaces -= 1
        if existing.interfaces <= 0 {
            devices.removeValue(forKey: id)
            movement.removeValue(forKey: id)
            if activeDeviceID == id { activeDeviceID = nil }
            Log.info(.device, "disconnected \(existing.name) [\(id)]")
        } else {
            devices[id] = existing
        }
        onDevicesChanged?()
    }

    /// Devices the user has assigned but that are not plugged in right now.
    var rememberedDisconnectedDevices: [PointerDevice] {
        store.config.assignments.keys
            .filter { devices[$0] == nil }
            .map { PointerDevice(id: $0,
                                 name: store.config.deviceNames[$0] ?? $0,
                                 interfaces: 0,
                                 isConnected: false) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var connectedDevices: [PointerDevice] {
        devices.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Identity

    private func identity(for device: IOHIDDevice) -> String? {
        let key = Self.cacheKey(device)
        if let cached = identityCache[key] { return cached }
        guard let computed = Self.computeIdentity(device) else { return nil }
        identityCache[key] = computed
        return computed
    }

    private static func cacheKey(_ device: IOHIDDevice) -> UInt {
        UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
    }

    /// Preference order: serial number, then location ID, then transport. See
    /// the device identity table in the README.
    static func computeIdentity(_ device: IOHIDDevice) -> String? {
        let vendor = intProperty(device, kIOHIDVendorIDKey) ?? 0
        let product = intProperty(device, kIOHIDProductIDKey) ?? 0

        // Bluetooth LE pointers routinely report vendor and product as 0. They
        // are still perfectly usable devices, so fall back to a slug of the
        // product name rather than refusing to see them at all.
        let base: String
        if vendor != 0 || product != 0 {
            base = String(format: "%04x:%04x", vendor, product)
        } else if let slug = slug(stringProperty(device, kIOHIDProductKey)) {
            base = "n" + slug
        } else {
            base = "unknown"
        }

        if let serial = stringProperty(device, kIOHIDSerialNumberKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !serial.isEmpty {
            return "\(base):s\(serial)"
        }
        if let location = intProperty(device, kIOHIDLocationIDKey), location != 0 {
            // The same device shows up with a sign-extended location on some
            // interfaces; normalise to 32 bits so both agree on one identity.
            let normalised = UInt32(truncatingIfNeeded: location)
            return base + ":l" + String(format: "%08x", normalised)
        }
        let transport = stringProperty(device, kIOHIDTransportKey) ?? "unknown"
        return "\(base):t\(transport)"
    }

    private static func slug(_ name: String?) -> String? {
        guard let name else { return nil }
        let mapped = name.lowercased().map { character -> Character in
            character.isLetter || character.isNumber ? character : "-"
        }
        let parts = String(mapped).split(separator: "-", omittingEmptySubsequences: true)
        let slug = parts.joined(separator: "-")
        return slug.isEmpty ? nil : slug
    }

    static func productName(_ device: IOHIDDevice) -> String? {
        if let product = stringProperty(device, kIOHIDProductKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !product.isEmpty {
            if let vendor = stringProperty(device, kIOHIDManufacturerKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !vendor.isEmpty,
               !product.localizedCaseInsensitiveContains(vendor) {
                return "\(vendor) \(product)"
            }
            return product
        }
        return nil
    }

    private static func stringProperty(_ device: IOHIDDevice, _ key: String) -> String? {
        IOHIDDeviceGetProperty(device, key as CFString) as? String
    }

    private static func intProperty(_ device: IOHIDDevice, _ key: String) -> Int? {
        (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue
    }

    // MARK: - Input

    fileprivate func handle(_ value: IOHIDValue) {
        // Long values are whole reports or absolute digitizer blobs; the scalar
        // axis and button elements are what matter here.
        guard IOHIDValueGetLength(value) <= 8 else { return }

        let element = IOHIDValueGetElement(value)
        let owner: IOHIDDevice? = IOHIDElementGetDevice(element)
        guard let owner, let id = identity(for: owner) else { return }
        if case .ignored = store.assignment(for: id) { return }

        let page = Int(IOHIDElementGetUsagePage(element))
        let usage = Int(IOHIDElementGetUsage(element))
        let amount = IOHIDValueGetIntegerValue(value)

        switch page {
        case kHIDPage_GenericDesktop:
            switch usage {
            case kHIDUsage_GD_X, kHIDUsage_GD_Y:
                guard amount != 0 else { return }
                if usage == kHIDUsage_GD_X {
                    onDeviceMoved?(id, Int(amount), 0)
                } else {
                    onDeviceMoved?(id, 0, Int(amount))
                }
                accumulate(Int(abs(amount)), for: id)
            case kHIDUsage_GD_Wheel, kHIDUsage_GD_Dial, kHIDUsage_GD_Z:
                guard amount != 0 else { return }
                onDeviceScrolled?(id, Int(amount))
                claim(id, reason: "scroll")
            default:
                return
            }

        case kHIDPage_Button:
            // Independent mode needs the release too, to end a drag.
            onDeviceButton?(id, usage, amount != 0)
            // For switching, press only: a release is the tail of intent already
            // acted on.
            guard amount != 0 else { return }
            claim(id, reason: "button \(usage)")

        case kHIDPage_Digitizer:
            switch usage {
            case kHIDUsage_Dig_Touch, kHIDUsage_Dig_TipSwitch,
                 kHIDUsage_Dig_TouchValid, kHIDUsage_Dig_InRange:
                guard amount != 0 else { return }
                claim(id, reason: "touch")
            default:
                return
            }

        default:
            return
        }
    }

    private func accumulate(_ delta: Int, for id: String) {
        // The device already holding the cursor never needs to re-claim it.
        if id == activeDeviceID {
            movement[id] = 0
            return
        }
        let threshold = max(1, store.config.movementSensitivity)
        let total = (movement[id] ?? 0) + delta
        guard total >= threshold else {
            movement[id] = total
            return
        }
        movement[id] = 0
        claim(id, reason: "moved \(total) ≥ \(threshold)")
    }

    /// A device takes the cursor. Buttons and touches arrive here directly,
    /// bypassing the movement threshold.
    private func claim(_ id: String, reason: String) {
        guard id != activeDeviceID else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let cooldown = store.config.switchCooldown
        if cooldown > 0, now - lastSwitch < cooldown {
            Log.debug(.device, "cooldown swallowed \(id) (\(reason))")
            return
        }
        lastSwitch = now
        let previous = activeDeviceID
        activeDeviceID = id
        movement.removeAll()
        Log.info(.device, "active: \(devices[id]?.name ?? id) (\(reason))")
        onActiveDeviceChanged?(id, previous)
    }
}

// MARK: - C callbacks

private func deviceMatched(context: UnsafeMutableRawPointer?,
                           result: IOReturn,
                           sender: UnsafeMutableRawPointer?,
                           device: IOHIDDevice) {
    guard let context else { return }
    Unmanaged<DeviceManager>.fromOpaque(context).takeUnretainedValue().add(device)
}

private func deviceRemoved(context: UnsafeMutableRawPointer?,
                           result: IOReturn,
                           sender: UnsafeMutableRawPointer?,
                           device: IOHIDDevice) {
    guard let context else { return }
    Unmanaged<DeviceManager>.fromOpaque(context).takeUnretainedValue().remove(device)
}

private func inputValueReceived(context: UnsafeMutableRawPointer?,
                                result: IOReturn,
                                sender: UnsafeMutableRawPointer?,
                                value: IOHIDValue) {
    guard let context else { return }
    Unmanaged<DeviceManager>.fromOpaque(context).takeUnretainedValue().handle(value)
}
