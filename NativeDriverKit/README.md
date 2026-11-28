# Dell Canvas 27 — Native macOS 27 HIDDriverKit Driver

This Xcode project builds a **native macOS HIDDriverKit System Extension (`com.dellcanvas.driver.hid.dext`)** embedded inside a SwiftUI host app (**`DellCanvasApp.app`**).

## Architecture

### 1. `DellCanvasHIDDriver.dext` (HIDDriverKit C++ / IIG)
Matches both USB HID interfaces of the Dell Canvas 27 (KV2718D) directly in `IOHIDFamily` with `IOProbeScore = 100000`:
- **`DellCanvasTouchDriver`** (`IOUserHIDEventDriver` subclass) — matches **Advanced Silicon CoolTouch (`0x2575:0x0204`)**:
  - Publishes driver-owned **`displayUUID`**, **`DisplayIntegrated = true`**, and **`SurfaceDimensions` (`596.7 × 335.7 mm`)** in `postProcessElements` and `Start` so macOS 27 `WindowServer` binds the touchscreen directly to `Dell KV2718D`.
  - Parses all 10 simultaneous finger contacts from CoolTouch Report ID `0x01` and dispatches native `IOHIDDigitizerTouchData` via **`dispatchDigitizerTouchEvent`**.
- **`DellCanvasPenDriver`** (`IOUserHIDEventService` subclass) — matches **Wacom ISD-V4 (`0x056a:0x4200`)**:
  - Sends Wacom Feature Report `0x02 = [0x02, 0x02]` over `IOHIDInterface::SetReport` to enable high-res pen reporting.
  - Overrides `PrimaryUsagePage`/`PrimaryUsage` to `Digitizer / Pen (0x0D:0x02)` and binds `displayUUID` + `DisplayIntegrated = true`.
  - Parses both standard (`0x02`) and high-res (`0x11`) 13-byte Wacom packets (4096 pressure levels, ±90° X/Y tilt, tip, eraser flip, barrel buttons) and dispatches native `IOHIDDigitizerStylusData` via **`dispatchDigitizerStylusEvent`**.
- **`DellCanvasUserClient`** (`IOUserClient` subclass):
  - Accepts live `displayUUID` updates, 2D affine calibration coefficients, and status queries from `DellCanvasApp` via `IOConnectCallStructMethod`.

### 2. `DellCanvasApp.app` (SwiftUI Host App)
- Installs / updates / uninstalls `DellCanvasHIDDriver.dext` via `OSSystemExtensionManager`.
- Auto-detects `Dell KV2718D` (`vendor=0x10ac, model=0x410c`), reads its live `CGDisplayCreateUUIDFromDisplayID` UUID, and pushes it into both running DriverKit services.
- Displays live packet counters, high-res pen status, and bound `displayUUID`.

---

## Setup & Signing Checklist (Apple Developer Account)

1. **Accept the Xcode license once:**
   ```bash
   sudo xcodebuild -license accept
   ```
2. **Sign into your Apple Developer account in Xcode:**
   Open **Xcode → Settings → Accounts** and sign in with your Apple ID.
3. **Request DriverKit entitlements (for SIP-enabled macOS):**
   At [developer.apple.com/system-extensions](https://developer.apple.com/system-extensions/), request these entitlements for your Team ID and bundle IDs (`com.dellcanvas.app` and `com.dellcanvas.driver.hid`, or your own reverse-DNS bundle IDs):
   - Host App:
     - `com.apple.developer.system-extension.install`
     - `com.apple.developer.driverkit.userclient-access`
   - DriverKit `.dext`:
     - `com.apple.developer.driverkit`
     - `com.apple.developer.driverkit.transport.hid`
     - `com.apple.developer.driverkit.family.hid.eventservice`
     - `com.apple.developer.driverkit.allow-any-userclient-access`
   *(For immediate local development while waiting for Apple entitlement approval, you can test with SIP disabled and `systemextensionsctl developer on`.)*
4. **Open and build in Xcode:**
   ```bash
   open /Volumes/AI/AI-Tools/Projects/Canvas-drivers/NativeDriverKit/DellCanvasDriver.xcodeproj
   ```
   - Select your **Team** under **Signing & Capabilities** for **both** `DellCanvasApp` and `DellCanvasHIDDriver`.
   - Build (`⌘B`), copy `DellCanvasApp.app` into `/Applications` *(required by macOS for System Extension installation!)*, launch it, and click **Install / Update Driver**.
   - Approve the extension in **System Settings → General → Login Items & Extensions → Driver Extensions**, then replug the Dell Canvas USB cable if macOS had already matched the default Apple driver.

## Diagnostic Commands

```bash
# Check System Extension status
systemextensionsctl list

# Verify your DriverKit services matched CoolTouch and ISD-V4 in IORegistry
ioreg -r -c AppleUserHIDEventService -l | grep -E "IOUserClass|Product|displayUUID|DisplayIntegrated"

# Watch live DriverKit & WindowServer digitizer logs
log stream --predicate 'process == "WindowServer" OR sender CONTAINS "DellCanvas"' --info
```
