# MouseAnchor

A native Swift menubar utility for macOS that pins each pointing device to a
display. Touch the mouse on the left desk, the cursor is on the left monitor.
Touch the trackpad, it's back on the laptop screen. No dragging across three
feet of desk.

Same problem space as [DynaMouse](https://github.com/projectstorm/dynamouse),
rebuilt in Swift/AppKit/IOKit instead of TypeScript/Electron.

## Requirements

- macOS 13 Ventura or later
- Xcode 15+ command line tools (`xcode-select --install`)
- Input Monitoring permission (the app asks on first launch)

## Build

```bash
make bundle                 # universal binary, ad-hoc signed, into ./build
make install                # copies to /Applications
```

For a real signed build:

```bash
make install SIGN_ID="Developer ID Application: Your Name (TEAMID)"
```

To iterate on the code without bundling:

```bash
swift run                   # launch-at-login is unavailable in this mode
```

## Read this before you file a bug about permissions

macOS records TCC grants (Input Monitoring, and everything else in Privacy &
Security) against an app's **code signing identity plus its path**. Two
consequences:

1. **Ad-hoc signing (`SIGN_ID = -`) means the grant dies on every rebuild.**
   The cdhash changes, macOS decides this is a different app, and you have to
   remove and re-add MouseAnchor in Privacy & Security → Input Monitoring. If
   you're going to run this daily, sign it once with a Developer ID and the
   problem disappears permanently.
2. **Keep it at a stable path.** `/Applications/MouseAnchor.app`. Running it
   out of `build/` and then moving it will invalidate the grant.

If the grant gets into a bad state, the reliable reset is:

```bash
tccutil reset ListenEvent com.ataande.MouseAnchor
```

## Permissions: what this app can and cannot see

MouseAnchor requests exactly one privilege: **Input Monitoring**. It needs it to
call `IOHIDManagerOpen` on devices in the Generic Desktop / Mouse usage page.

It does **not** request Accessibility. That is a deliberate design choice worth
being explicit about, because DynaMouse does. Accessibility is required for
`CGEventTap`, which is the API that lets a process observe and modify the entire
system event stream — every keystroke in every app. MouseAnchor never installs a
tap. It reads HID reports from pointer devices directly and moves the cursor with
`CGWarpMouseCursorPosition`, which is unprivileged.

Concretely, the app's read access is limited to X/Y deltas, wheel ticks and
button states from mice and trackpads. It cannot see keyboard input, window
contents, or what you are typing. It makes no network calls and has no analytics.
The only thing it writes is
`~/Library/Application Support/MouseAnchor/config.json`.

## Architecture

```
main.swift              Entry point, accessory activation policy
AppDelegate             Wiring, permission gating, sleep/wake, startup delay
DeviceManager           IOHIDManager: enumerate pointers, detect the active one
DisplayManager          CGDisplay enumeration, persistent UUIDs, hot-plug
CursorController        Decides the target point and warps there
Configuration           Codable settings + position memory, JSON on disk
StatusMenuController    NSStatusItem, menu rebuilt on every open
LaunchAtLogin           SMAppService wrapper
Log                     os.Logger plus optional rotating file log
```

Flow on every input event:

```
HID report ──► DeviceManager
                 │  is this device ignored?           ─► drop
                 │  accumulate movement < threshold?  ─► drop
                 │  within switch cooldown?           ─► drop
                 └─► active device changed
                         │
                         ▼
                  CursorController
                     save outgoing device's position (if still on its display)
                     look up assignment for incoming device
                     already on target display?        ─► do nothing
                     remembered point, else display centre
                     clamp to current bounds ─► CGWarpMouseCursorPosition
```

### Two design details that matter

**Coordinate spaces.** AppKit (`NSScreen.frame`, `NSEvent.mouseLocation`) puts
the origin at the bottom-left with y increasing upward. CoreGraphics
(`CGDisplayBounds`, `CGWarpMouseCursorPosition`, `CGEvent.location`) puts it at
the top-left with y increasing downward. Mixing them produces cursors that jump
to the mirror image of where you wanted, and only on non-primary displays, which
makes it a miserable bug to chase. This codebase works exclusively in
CoreGraphics coordinates and touches AppKit only to read `localizedName` off a
display. Nothing flips an axis anywhere, because nothing mixes the spaces.

**Warp suppression.** `CGWarpMouseCursorPosition` decouples the physical mouse
from the cursor and suppresses local events for roughly a quarter second
afterwards, which reads as the app being broken. `CursorController.warp` sets
`setLocalEventsFilterDuringSuppressionState(.permitLocalMouseEvents…)` and calls
`CGAssociateMouseAndMouseCursorPosition(1)` immediately after the warp. Both are
required; either alone still stutters.

## Device identity

Assignments key off a stable device ID, in preference order:

| Available | ID form | Survives |
|---|---|---|
| Serial number | `vendor:product:sSERIAL` | replug into any port, reboot |
| Location ID | `vendor:product:lLOCATION` | reboot, replug into the *same* port |
| Neither | `vendor:product:tTRANSPORT` | reboot only |

Most Bluetooth and better-quality USB devices report a serial. Cheap mice often
don't, which is why the location fallback exists: it keeps two identical mice
distinguishable as long as each stays in its own port. Move one to a different
port and it will show up as a new, unassigned device.

A single physical mouse frequently publishes several HID interfaces. They share
an identity and are folded into one menu entry.

## Configuration

| Setting | Default | Notes |
|---|---|---|
| Movement sensitivity | 4 | HID units a device must move before it takes the cursor. Raise it if a mouse with a drifting sensor steals focus while sitting still. |
| Switch cooldown | 0.12s | Not exposed in the menu; edit `config.json`. Prevents two twitchy devices ping-ponging. |
| Startup delay | 0 | Raise to 5–10s if devices are still enumerating at login. |
| Remember position per display | on | Off means every switch lands at the display centre. |

Assignment options per device: a specific display, **Unmanaged** (cursor left
wherever it is), or **Ignored** (device hidden and its input discarded).

Button clicks and finger-down on a trackpad bypass the movement threshold
entirely — a click is unambiguous intent.

## Known limitations

- Two identical serial-less mice in the same USB hub port (via a KVM that
  re-enumerates) can collide onto one ID.
- Apple trackpads route most gestures through a private interface, not the
  public HID mouse collection. Basic movement and clicks are detected reliably;
  exotic multi-finger gestures may not register as activity.
- If a device is assigned to a display that isn't connected, the app leaves the
  cursor alone rather than guessing. The assignment is preserved for when the
  display returns.
- The cursor is never locked to a display. You can still drag across screens
  manually; the assignment reasserts itself on the next device switch.
- Independent pointers never start while the MouseAnchor window is open. That
  mode feeds the app's own controls synthesised clicks, so switching it on from
  the window arms it instead and it starts when you close the window — the
  window says as much under the checkbox.
- If MouseAnchor is killed while independent pointers are live, the next launch
  comes up with the mode off instead of walking straight back into it. Switch it
  on again from the menu bar or the window.

## License

MIT.
