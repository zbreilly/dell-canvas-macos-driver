import Foundation
import AppKit
import CoreGraphics
import ApplicationServices
import IOKit.hid

final class CanvasAppDelegate: NSObject, NSApplicationDelegate {
    private let prefs = DriverPreferences()
    private let mapper = DisplayMapper()
    private lazy var penEngine = PenEngine(mapper: mapper)
    private lazy var touchEngine = TouchEngine(mapper: mapper, penEngine: penEngine)
    private lazy var hidController = HIDController(penEngine: penEngine, touchEngine: touchEngine)

    private var statusItem: NSStatusItem!
    private var permissionTimer: Timer?
    private var lastAccessibilityOK = false
    private var lastInputMonitoringOK = false
    private var activeCalibration: CalibrationWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        prefs.apply(to: mapper, pen: penEngine, touch: touchEngine)
        mapper.startObserving()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon()

        mapper.onDisplaysChanged = { [weak self] _, _ in
            self?.rebuildMenu()
        }
        hidController.onStateChanged = { [weak self] _ in
            DispatchQueue.main.async {
                self?.updateStatusIcon()
                self?.rebuildMenu()
            }
        }

        // Prompt for Input Monitoring / Accessibility if missing on first launch
        let axOK = AXIsProcessTrusted()
        let hidAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        if !axOK {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        if hidAccess != kIOHIDAccessTypeGranted {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }

        lastAccessibilityOK = axOK
        lastInputMonitoringOK = (hidAccess == kIOHIDAccessTypeGranted)

        hidController.start()
        rebuildMenu()

        // Periodically check if permissions were newly granted in System Settings, then auto-reconnect
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.checkPermissions()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionTimer?.invalidate()
        hidController.stop()
        mapper.stopObserving()
    }

    private func checkPermissions() {
        let axOK = AXIsProcessTrusted()
        let hidOK = (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)
        if axOK != lastAccessibilityOK || hidOK != lastInputMonitoringOK {
            lastAccessibilityOK = axOK
            lastInputMonitoringOK = hidOK
            if hidOK && hidController.state.inputMonitoringDenied {
                hidController.start()
            }
            updateStatusIcon()
            rebuildMenu()
        }
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let st = hidController.state
        let permsOK = AXIsProcessTrusted() && (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)

        let symbolName: String
        if !permsOK {
            symbolName = "exclamationmark.triangle"
        } else if st.penConnected && st.touchConnected {
            symbolName = "pencil.and.outline"
        } else if st.penConnected || st.touchConnected {
            symbolName = "pencil.tip"
        } else {
            symbolName = "display"
        }

        if let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Dell Canvas Driver") {
            img.isTemplate = true
            button.image = img
            button.title = ""
        } else {
            button.title = permsOK ? "Canvas" : "Canvas!"
        }
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        let st = hidController.state
        let axOK = AXIsProcessTrusted()
        let hidOK = (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)

        // Header
        let header = NSMenuItem(title: "Dell Canvas 27 Driver", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        // Hardware status
        let penStatus = st.penConnected
            ? "Pen (ISD-V4): Connected\(st.penSeized ? " · Seized" : " · Shared")\(st.penHighResMode ? " · Hi-Res" : "")"
            : "Pen (ISD-V4): Not Connected"
        let touchStatus = st.touchConnected
            ? "Touch (CoolTouch): Connected\(st.touchSeized ? " · Seized" : " · Shared")"
            : "Touch (CoolTouch): Not Connected"

        for title in [penStatus, touchStatus] {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        // Permissions warning if needed
        if !axOK || !hidOK {
            menu.addItem(.separator())
            if !hidOK {
                let item = NSMenuItem(
                    title: "Grant Input Monitoring Permission…",
                    action: #selector(openInputMonitoringSettings),
                    keyEquivalent: ""
                )
                item.target = self
                menu.addItem(item)
            }
            if !axOK {
                let item = NSMenuItem(
                    title: "Grant Accessibility Permission…",
                    action: #selector(openAccessibilitySettings),
                    keyEquivalent: ""
                )
                item.target = self
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        // Target Display Submenu
        let displayMenu = NSMenu()
        let autoItem = NSMenuItem(title: "Auto-Detect Dell Canvas (KV2718D)", action: #selector(selectAutoDisplay), keyEquivalent: "")
        autoItem.target = self
        autoItem.state = prefs.preferredDisplayID == nil ? .on : .off
        displayMenu.addItem(autoItem)
        displayMenu.addItem(.separator())
        for d in mapper.displays {
            let item = NSMenuItem(title: d.summary, action: #selector(selectDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: d.id)
            item.state = (mapper.targetDisplay?.id == d.id && prefs.preferredDisplayID != nil) ? .on : .off
            displayMenu.addItem(item)
        }
        let targetTitle = mapper.targetDisplay?.name ?? "None"
        let displayParent = NSMenuItem(title: "Target Display: \(targetTitle)", action: nil, keyEquivalent: "")
        displayParent.submenu = displayMenu
        menu.addItem(displayParent)

        // Calibration Submenu (Stylus & Touch)
        let calMenu = NSMenu()
        let calStylusItem = NSMenuItem(
            title: prefs.penCalibration.isIdentity ? "Calibrate Stylus (5-Point)…" : "Recalibrate Stylus (5-Point) ✓…",
            action: #selector(startStylusCalibration),
            keyEquivalent: ""
        )
        calStylusItem.target = self
        calMenu.addItem(calStylusItem)

        let resetStylusItem = NSMenuItem(
            title: "Reset Stylus Calibration",
            action: #selector(resetStylusCalibration),
            keyEquivalent: ""
        )
        resetStylusItem.target = self
        resetStylusItem.isEnabled = !prefs.penCalibration.isIdentity
        calMenu.addItem(resetStylusItem)

        calMenu.addItem(.separator())

        let calTouchItem = NSMenuItem(
            title: prefs.touchCalibration.isIdentity ? "Calibrate Touchscreen (5-Point)…" : "Recalibrate Touchscreen (5-Point) ✓…",
            action: #selector(startTouchCalibration),
            keyEquivalent: ""
        )
        calTouchItem.target = self
        calMenu.addItem(calTouchItem)

        let resetTouchItem = NSMenuItem(
            title: "Reset Touchscreen Calibration",
            action: #selector(resetTouchCalibration),
            keyEquivalent: ""
        )
        resetTouchItem.target = self
        resetTouchItem.isEnabled = !prefs.touchCalibration.isIdentity
        calMenu.addItem(resetTouchItem)

        let calParent = NSMenuItem(title: "Calibration", action: nil, keyEquivalent: "")
        calParent.submenu = calMenu
        menu.addItem(calParent)

        menu.addItem(.separator())

        // Toggles
        menu.addItem(makeToggle("Enable Pen Input", checked: prefs.penEnabled, action: #selector(togglePen)))
        menu.addItem(makeToggle("Enable Touch Input", checked: prefs.touchEnabled, action: #selector(toggleTouch)))
        menu.addItem(makeToggle("Palm Rejection (While Pen Active)", checked: prefs.palmRejection, action: #selector(togglePalmRejection)))
        menu.addItem(makeToggle("Natural Scrolling (2-Finger)", checked: prefs.naturalScrolling, action: #selector(toggleNaturalScroll)))
        menu.addItem(makeToggle("Long-Press Right Click", checked: prefs.longPressRightClick, action: #selector(toggleLongPress)))
        menu.addItem(makeToggle("3-Finger Space / Mission Control Swipes", checked: prefs.threeFingerGestures, action: #selector(toggleThreeFinger)))

        menu.addItem(.separator())

        // Pen Barrel Buttons
        menu.addItem(makeBarrelSubmenu(
            title: "Lower Barrel Button: \(prefs.barrel1Action.rawValue)",
            current: prefs.barrel1Action,
            selector: #selector(selectBarrel1(_:))
        ))
        menu.addItem(makeBarrelSubmenu(
            title: "Upper Barrel Button: \(prefs.barrel2Action.rawValue)",
            current: prefs.barrel2Action,
            selector: #selector(selectBarrel2(_:))
        ))

        // Pressure Curve
        let curveMenu = NSMenu()
        let curves: [(String, Double)] = [("Soft (0.7)", 0.7), ("Linear (1.0)", 1.0), ("Firm (1.4)", 1.4)]
        for (label, gamma) in curves {
            let item = NSMenuItem(title: label, action: #selector(selectPressureGamma(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: gamma)
            item.state = abs(prefs.pressureGamma - gamma) < 0.05 ? .on : .off
            curveMenu.addItem(item)
        }
        let curveParent = NSMenuItem(title: String(format: "Pressure Curve (%.1f)", prefs.pressureGamma), action: nil, keyEquivalent: "")
        curveParent.submenu = curveMenu
        menu.addItem(curveParent)

        // Totem Dial Mode
        let totemMenu = NSMenu()
        for mode in TotemDialMode.allCases {
            let item = NSMenuItem(title: mode.rawValue, action: #selector(selectTotemMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = prefs.totemMode == mode ? .on : .off
            totemMenu.addItem(item)
        }
        let totemParent = NSMenuItem(title: "Totem Dial: \(prefs.totemMode.rawValue)", action: nil, keyEquivalent: "")
        totemParent.submenu = totemMenu
        menu.addItem(totemParent)

        menu.addItem(.separator())

        let reconnectItem = NSMenuItem(title: "Reconnect Devices", action: #selector(reconnectDevices), keyEquivalent: "r")
        reconnectItem.target = self
        menu.addItem(reconnectItem)

        let quitItem = NSMenuItem(title: "Quit CanvasDriver", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func makeToggle(_ title: String, checked: Bool, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.state = checked ? .on : .off
        return item
    }

    private func makeBarrelSubmenu(title: String, current: BarrelButtonAction, selector: Selector) -> NSMenuItem {
        let sub = NSMenu()
        for action in BarrelButtonAction.allCases {
            let item = NSMenuItem(title: action.rawValue, action: selector, keyEquivalent: "")
            item.target = self
            item.representedObject = action.rawValue
            item.state = (current == action) ? .on : .off
            sub.addItem(item)
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = sub
        return parent
    }

    // MARK: - Actions

    @objc private func openInputMonitoringSettings() {
        _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openAccessibilitySettings() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func selectAutoDisplay() {
        prefs.preferredDisplayID = nil
        mapper.preferredDisplayID = nil
        mapper.refreshDisplays()
        rebuildMenu()
    }

    @objc private func selectDisplay(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        let id = CGDirectDisplayID(num.uint32Value)
        prefs.preferredDisplayID = id
        mapper.setTargetDisplay(id: id)
        rebuildMenu()
    }

    @objc private func togglePen() {
        prefs.penEnabled.toggle()
        penEngine.enabled = prefs.penEnabled
        rebuildMenu()
    }

    @objc private func toggleTouch() {
        prefs.touchEnabled.toggle()
        touchEngine.enabled = prefs.touchEnabled
        if !prefs.touchEnabled { touchEngine.cancelActiveGesture() }
        rebuildMenu()
    }

    @objc private func togglePalmRejection() {
        prefs.palmRejection.toggle()
        touchEngine.palmRejectionEnabled = prefs.palmRejection
        rebuildMenu()
    }

    @objc private func toggleNaturalScroll() {
        prefs.naturalScrolling.toggle()
        touchEngine.naturalScrolling = prefs.naturalScrolling
        rebuildMenu()
    }

    @objc private func toggleLongPress() {
        prefs.longPressRightClick.toggle()
        touchEngine.longPressRightClick = prefs.longPressRightClick
        rebuildMenu()
    }

    @objc private func toggleThreeFinger() {
        prefs.threeFingerGestures.toggle()
        touchEngine.threeFingerGestures = prefs.threeFingerGestures
        rebuildMenu()
    }

    @objc private func selectBarrel1(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let act = BarrelButtonAction(rawValue: raw) else { return }
        prefs.barrel1Action = act
        penEngine.barrel1Action = act
        rebuildMenu()
    }

    @objc private func selectBarrel2(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let act = BarrelButtonAction(rawValue: raw) else { return }
        prefs.barrel2Action = act
        penEngine.barrel2Action = act
        rebuildMenu()
    }

    @objc private func selectPressureGamma(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber else { return }
        prefs.pressureGamma = num.doubleValue
        penEngine.pressureGamma = num.doubleValue
        rebuildMenu()
    }

    @objc private func selectTotemMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = TotemDialMode(rawValue: raw) else { return }
        prefs.totemMode = mode
        touchEngine.totemMode = mode
        rebuildMenu()
    }

    @objc private func startStylusCalibration() {
        startCalibration(mode: .stylus)
    }

    @objc private func startTouchCalibration() {
        startCalibration(mode: .touch)
    }

    private func startCalibration(mode: CalibrationMode) {
        activeCalibration?.cancel()
        touchEngine.cancelActiveGesture()

        guard let screen = mapper.targetNSScreen() else { return }
        let ctrl = CalibrationWindowController(
            mode: mode,
            screen: screen,
            onComplete: { [weak self] calibration in
                guard let self else { return }
                self.hidController.penCalibrationInterceptor = nil
                self.hidController.touchCalibrationInterceptor = nil
                switch mode {
                case .stylus:
                    self.prefs.penCalibration = calibration
                    self.mapper.penCalibration = calibration
                case .touch:
                    self.prefs.touchCalibration = calibration
                    self.mapper.touchCalibration = calibration
                }
                self.activeCalibration = nil
                self.rebuildMenu()
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.hidController.penCalibrationInterceptor = nil
                self.hidController.touchCalibrationInterceptor = nil
                self.activeCalibration = nil
            }
        )

        activeCalibration = ctrl
        switch mode {
        case .stylus:
            hidController.penCalibrationInterceptor = { [weak ctrl] report in
                guard report.inRange else { return }
                ctrl?.handleRawInput(nx: report.normalizedX, ny: report.normalizedY, pressed: report.isTouchingGlass)
            }
        case .touch:
            hidController.touchCalibrationInterceptor = { [weak ctrl] frame in
                if let first = frame.activeContacts.first {
                    ctrl?.handleRawInput(nx: first.normalizedX, ny: first.normalizedY, pressed: true)
                } else {
                    ctrl?.handleRawInput(nx: 0, ny: 0, pressed: false)
                }
            }
        }
        ctrl.show()
    }

    @objc private func resetStylusCalibration() {
        prefs.penCalibration = .identity
        mapper.penCalibration = .identity
        rebuildMenu()
    }

    @objc private func resetTouchCalibration() {
        prefs.touchCalibration = .identity
        mapper.touchCalibration = .identity
        rebuildMenu()
    }

    @objc private func reconnectDevices() {
        mapper.refreshDisplays()
        hidController.start()
        rebuildMenu()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry Point

@main
enum CanvasDriverMain {
    static func main() {
        let args = Set(CommandLine.arguments.dropFirst())

        if args.contains("--help") || args.contains("-h") {
            print("""
            CanvasDriver — Native macOS Pen & Touch Driver for Dell Canvas 27 (KV2718D)

            Usage:
              CanvasDriver             Launch as a macOS menu bar application
              CanvasDriver --cli       Run headless in the terminal (active pen & touch)
              CanvasDriver --dump      Print live parsed HID packets from pen/touch/totem without injecting events
              CanvasDriver --displays  List connected displays and exit
            """)
            exit(0)
        }

        if args.contains("--displays") {
            let mapper = DisplayMapper()
            for d in mapper.displays {
                let tag = (d.id == mapper.targetDisplay?.id) ? " [TARGET]" : ""
                print("\(d.summary) vendor=0x\(String(d.vendorID, radix: 16)) model=0x\(String(d.modelID, radix: 16)) rot=\(Int(d.rotation))°\(tag)")
            }
            exit(0)
        }

        if args.contains("--dump") || args.contains("--cli") {
            let mapper = DisplayMapper()
            mapper.startObserving()
            let pen = PenEngine(mapper: mapper)
            let touch = TouchEngine(mapper: mapper, penEngine: pen)
            let hid = HIDController(penEngine: pen, touchEngine: touch)
            hid.dumpRawPackets = args.contains("--dump")

            if let target = mapper.targetDisplay {
                fputs("[CanvasDriver] Mapped to target display: \(target.summary)\n", stderr)
            }
            fputs("[CanvasDriver] Accessibility=\(AXIsProcessTrusted()), InputMonitoring=\(IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)\n", stderr)
            if hid.dumpRawPackets {
                fputs("[CanvasDriver] Packet dump mode active — touch the Dell Canvas or hover the pen (Ctrl+C to stop).\n", stderr)
            }
            hid.start()
            CFRunLoopRun()
            exit(0)
        }

        // Default: launch menu bar GUI app
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = CanvasAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
