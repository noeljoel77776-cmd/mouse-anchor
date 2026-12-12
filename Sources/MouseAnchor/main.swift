import AppKit

// No dock icon, no menu bar menu of its own: this is a status-item-only app.
// LSUIElement in Info.plist covers the bundled case; setting the policy here
// keeps `swift run` behaving the same way.
let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
