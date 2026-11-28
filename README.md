# Dell Canvas 27 (KV2718D) macOS Driver

Open-source macOS **HIDDriverKit** driver and companion app bringing native pen, pressure, tilt, and 10-point multi-touch support to the **Dell Canvas 27 (KV2718D)** on modern macOS (macOS 15+ / macOS 27).

## Target Hardware

The Dell Canvas 27 pairs two USB HID input controllers inside its built-in USB hub:

| Subsystem | Manufacturer | USB VID:PID | HID Capabilities |
|---|---|---|---|
| **Pen Digitizer** | Wacom (`ISD-V4`) | `0x056a:0x4200` | Standard (`0x02`, 29837×16783) & High-Res (`0x11`, 59674×33566) modes, 4096-level tip pressure, ±90° X/Y tilt, hover, eraser flip, dual barrel switches |
| **Multi-Touch Panel** | Advanced Silicon (`CoolTouch® System`) | `0x2575:0x0204` | 10-point capacitive multi-touch (`0x01`, 0..32767 X/Y) + Dell Canvas Totem dial (`0x05`) |

*(The display's integrated USB 3.0 hub and DisplayPort/HDMI 3.5 mm audio port work out-of-the-box with macOS's built-in drivers.)*

## Repository Structure

- **`NativeDriverKit/`** — Primary native **HIDDriverKit System Extension** (`.dext`) + SwiftUI host app:
  - `Driver/DellCanvasTouchDriver.{iig,cpp}` (`IOUserHIDEventDriver` subclass) — matches CoolTouch (`2575:0204`), binds driver-owned `displayUUID` + `DisplayIntegrated`, and dispatches native multi-touch events via `dispatchDigitizerTouchEvent`.
  - `Driver/DellCanvasPenDriver.{iig,cpp}` (`IOUserHIDEventService` subclass) — matches Wacom ISD-V4 (`056a:4200`), sends the mode-switch feature report (`0x02`), binds `displayUUID`, and dispatches native stylus events via `dispatchDigitizerStylusEvent`.
  - `Driver/DellCanvasUserClient.{iig,cpp}` (`IOUserClient` subclass) — IPC interface allowing `DellCanvasApp` to supply the monitor's live `displayUUID`, optional 2D affine calibration matrix, and read live status.
  - `App/` — SwiftUI host app managing `OSSystemExtensionManager` installation and live display UUID binding.
  - `DellCanvasDriver.xcodeproj` — Ready-to-sign Xcode project. See [NativeDriverKit/README.md](NativeDriverKit/README.md) for build & signing steps.
- **`Sources/` & `Tests/`** — Standalone user-space Swift fallback prototype (`CanvasDriver.app`) using `IOHIDManager` + `CGEvent` with a 5-point stylus/touch calibration utility and unit tests.

## Required DriverKit Entitlements

- **DriverKit `.dext` (`com.zacharyreilly.dellcanvas.driver.hid`):**
  - `com.apple.developer.driverkit`
  - `com.apple.developer.driverkit.transport.hid`
  - `com.apple.developer.driverkit.family.hid.eventservice`
- **Host App (`com.zacharyreilly.dellcanvas.app`):**
  - `com.apple.developer.system-extension.install`
  - `com.apple.developer.driverkit.userclient-access` → `["com.zacharyreilly.dellcanvas.driver.hid"]`

## License

MIT
