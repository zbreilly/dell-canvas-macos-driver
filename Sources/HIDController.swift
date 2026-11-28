import Foundation
import IOKit
import IOKit.hid

public struct DeviceConnectionState: Equatable {
    public var penConnected: Bool = false
    public var penSeized: Bool = false
    public var penHighResMode: Bool = false
    public var touchConnected: Bool = false
    public var touchSeized: Bool = false
    public var inputMonitoringDenied: Bool = false
}

/// Manages USB HID connections to the Dell Canvas 27's two input controllers:
///   1. Wacom ISD-V4 Pen Digitizer (VID 0x056a, PID 0x4200)
///   2. Advanced Silicon CoolTouch Touchscreen + Totem (VID 0x2575, PID 0x0204)
public final class HIDController {
    public private(set) var state = DeviceConnectionState()
    public var onStateChanged: ((DeviceConnectionState) -> Void)?
    public var dumpRawPackets: Bool = false

    /// Optional interceptors used by the calibration UI to read raw normalized sensor data
    /// without injecting CGEvents into macOS.
    public var penCalibrationInterceptor: ((PenReport) -> Void)?
    public var touchCalibrationInterceptor: ((TouchFrame) -> Void)?

    private let penEngine: PenEngine
    private let touchEngine: TouchEngine

    private var manager: IOHIDManager?
    private var penDevice: IOHIDDevice?
    private var touchDevice: IOHIDDevice?

    private var penBuffer = [UInt8](repeating: 0, count: 64)
    private var touchBuffer = [UInt8](repeating: 0, count: 128)
    private var packetCounter: UInt64 = 0

    public init(penEngine: PenEngine, touchEngine: TouchEngine) {
        self.penEngine = penEngine
        self.touchEngine = touchEngine
    }

    deinit {
        stop()
    }

    public func start() {
        stop()

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [
            [
                kIOHIDVendorIDKey: DellCanvasUSB.wacomVendorID,
                kIOHIDProductIDKey: DellCanvasUSB.wacomISDV4ProductID
            ],
            [
                kIOHIDVendorIDKey: DellCanvasUSB.coolTouchVendorID,
                kIOHIDProductIDKey: DellCanvasUSB.coolTouchProductID
            ]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(mgr, matches as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, hidDeviceMatchedCallback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, hidDeviceRemovedCallback, context)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)

        let openRet = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        if openRet == kIOReturnNotPermitted {
            state.inputMonitoringDenied = true
            log("Input Monitoring permission required (IOHIDManagerOpen returned kIOReturnNotPermitted).")
        } else if openRet != kIOReturnSuccess {
            log(String(format: "IOHIDManagerOpen returned 0x%08x", UInt32(bitPattern: openRet)))
        } else {
            state.inputMonitoringDenied = false
        }

        self.manager = mgr
        onStateChanged?(state)
    }

    public func stop() {
        if let dev = penDevice {
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            penDevice = nil
        }
        if let dev = touchDevice {
            touchEngine.cancelActiveGesture()
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            touchDevice = nil
        }
        if let mgr = manager {
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            manager = nil
        }
        state.penConnected = false
        state.penSeized = false
        state.penHighResMode = false
        state.touchConnected = false
        state.touchSeized = false
        onStateChanged?(state)
    }

    fileprivate func handleDeviceMatched(_ device: IOHIDDevice) {
        let vid = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int) ?? 0
        let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int) ?? 0
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        if vid == DellCanvasUSB.wacomVendorID && pid == DellCanvasUSB.wacomISDV4ProductID {
            let seized = openDevice(device, label: "Wacom ISD-V4 Pen")
            penDevice = device
            state.penConnected = true
            state.penSeized = seized
            state.inputMonitoringDenied = false

            // Try switching Wacom ISD-V4 into high-resolution vendor pen mode (Feature Report 0x02, value 0x02)
            state.penHighResMode = enableWacomPenMode(device)

            penBuffer.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                IOHIDDeviceRegisterInputReportCallback(
                    device,
                    base,
                    buf.count,
                    penInputReportCallback,
                    ctx
                )
            }
            onStateChanged?(state)
        } else if vid == DellCanvasUSB.coolTouchVendorID && pid == DellCanvasUSB.coolTouchProductID {
            let seized = openDevice(device, label: "CoolTouch Touchscreen")
            touchDevice = device
            state.touchConnected = true
            state.touchSeized = seized
            state.inputMonitoringDenied = false

            touchBuffer.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                IOHIDDeviceRegisterInputReportCallback(
                    device,
                    base,
                    buf.count,
                    touchInputReportCallback,
                    ctx
                )
            }
            onStateChanged?(state)
        }
    }

    fileprivate func handleDeviceRemoved(_ device: IOHIDDevice) {
        if let pen = penDevice, CFEqual(pen, device) {
            log("Wacom ISD-V4 Pen disconnected.")
            penDevice = nil
            state.penConnected = false
            state.penSeized = false
            state.penHighResMode = false
            onStateChanged?(state)
        } else if let touch = touchDevice, CFEqual(touch, device) {
            log("CoolTouch Touchscreen disconnected.")
            touchEngine.cancelActiveGesture()
            touchDevice = nil
            state.touchConnected = false
            state.touchSeized = false
            onStateChanged?(state)
        }
    }

    private func openDevice(_ device: IOHIDDevice, label: String) -> Bool {
        // Attempt exclusive seize so macOS's generic mouse/digitizer driver doesn't move the cursor to the wrong display
        let seizeRet = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice))
        if seizeRet == kIOReturnSuccess {
            log("\(label) connected (seized exclusively).")
            return true
        }
        let sharedRet = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        if sharedRet == kIOReturnSuccess {
            log(String(format: "%@ connected (shared mode; seize returned 0x%08x).", label, UInt32(bitPattern: seizeRet)))
            return false
        }
        if sharedRet == kIOReturnNotPermitted {
            state.inputMonitoringDenied = true
            log("\(label) open denied — grant Input Monitoring permission in System Settings.")
        } else {
            log(String(format: "%@ open failed: 0x%08x", label, UInt32(bitPattern: sharedRet)))
        }
        return false
    }

    /// Sends Wacom ISD-V4 Feature Report 0x02 = [0x02, 0x02] to switch from boot mouse mode to full pen mode.
    private func enableWacomPenMode(_ device: IOHIDDevice) -> Bool {
        var report: [UInt8] = [0x02, 0x02]
        let ret = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, CFIndex(0x02), &report, report.count)
        if ret == kIOReturnSuccess {
            log("Wacom ISD-V4 switched to full pen report mode (feature report 0x02 = 0x02).")
            return true
        }
        log(String(format: "Wacom ISD-V4 feature report 0x02 returned 0x%08x (will accept default pen reports).", UInt32(bitPattern: ret)))
        return false
    }

    fileprivate func handlePenReport(_ bytes: UnsafePointer<UInt8>, length: Int) {
        let buffer = UnsafeBufferPointer(start: bytes, count: length)
        if dumpRawPackets {
            packetCounter += 1
            let hex = buffer.map { String(format: "%02x", $0) }.joined(separator: " ")
            if let parsed = HIDParsers.parseWacomISDV4(buffer) {
                log(String(
                    format: "[PEN #%llu id=0x%02x] inRange=%d tip=%d eraser=%d inv=%d b1=%d b2=%d x=%u/%u y=%u/%u p=%u tilt=(%d,%d) raw=[%@]",
                    packetCounter, parsed.reportID,
                    parsed.inRange ? 1 : 0, parsed.tipSwitch ? 1 : 0, parsed.eraser ? 1 : 0,
                    parsed.invert ? 1 : 0, parsed.barrelSwitch1 ? 1 : 0, parsed.barrelSwitch2 ? 1 : 0,
                    parsed.rawX, parsed.maxX, parsed.rawY, parsed.maxY,
                    parsed.rawPressure, parsed.rawTiltX, parsed.rawTiltY, hex
                ))
            } else {
                log("[PEN RAW len=\(length)] \(hex)")
            }
            return
        }

        if let report = HIDParsers.parseWacomISDV4(buffer) {
            if report.reportID == 0x11 && !state.penHighResMode {
                state.penHighResMode = true
                onStateChanged?(state)
            }
            if let interceptor = penCalibrationInterceptor {
                interceptor(report)
                return
            }
            penEngine.process(report)
        }
    }

    fileprivate func handleTouchReport(_ bytes: UnsafePointer<UInt8>, length: Int) {
        let buffer = UnsafeBufferPointer(start: bytes, count: length)
        let reportID = length > 0 ? buffer[0] : 0

        if dumpRawPackets {
            packetCounter += 1
            if reportID == 0x01, let frame = HIDParsers.parseCoolTouch(buffer) {
                let desc = frame.activeContacts.map { "#\($0.id)(\($0.rawX),\($0.rawY))" }.joined(separator: " ")
                log("[TOUCH #\(packetCounter) active=\(frame.activeContacts.count)/\(frame.reportedCount)] \(desc)")
            } else if reportID == 0x05, let totem = HIDParsers.parseTotem(buffer) {
                log("[TOTEM #\(packetCounter)] tip=\(totem.tipSwitch) btn=\(totem.buttonPressed) rot=\(totem.rotationDelta) pos=(\(totem.rawX),\(totem.rawY)) az=\(totem.azimuth)")
            } else {
                let hex = buffer.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
                log("[TOUCH RAW id=0x\(String(reportID, radix: 16)) len=\(length)] \(hex)")
            }
            return
        }

        if reportID == 0x01, let frame = HIDParsers.parseCoolTouch(buffer) {
            if let interceptor = touchCalibrationInterceptor {
                interceptor(frame)
                return
            }
            // Also block normal touch events while stylus calibration overlay is active
            if penCalibrationInterceptor != nil { return }
            touchEngine.process(frame)
        } else if reportID == 0x05, let totem = HIDParsers.parseTotem(buffer) {
            if penCalibrationInterceptor != nil || touchCalibrationInterceptor != nil { return }
            touchEngine.processTotem(totem)
        }
    }

    private func log(_ msg: String) {
        fputs("[CanvasDriver] \(msg)\n", stderr)
        fflush(stderr)
    }
}

// MARK: - C Callbacks

private func hidDeviceMatchedCallback(
    _ context: UnsafeMutableRawPointer?,
    _ result: IOReturn,
    _ sender: UnsafeMutableRawPointer?,
    _ device: IOHIDDevice
) {
    guard let context else { return }
    let ctrl = Unmanaged<HIDController>.fromOpaque(context).takeUnretainedValue()
    ctrl.handleDeviceMatched(device)
}

private func hidDeviceRemovedCallback(
    _ context: UnsafeMutableRawPointer?,
    _ result: IOReturn,
    _ sender: UnsafeMutableRawPointer?,
    _ device: IOHIDDevice
) {
    guard let context else { return }
    let ctrl = Unmanaged<HIDController>.fromOpaque(context).takeUnretainedValue()
    ctrl.handleDeviceRemoved(device)
}

private func penInputReportCallback(
    _ context: UnsafeMutableRawPointer?,
    _ result: IOReturn,
    _ sender: UnsafeMutableRawPointer?,
    _ type: IOHIDReportType,
    _ reportID: UInt32,
    _ report: UnsafeMutablePointer<UInt8>,
    _ reportLength: CFIndex
) {
    guard let context, result == kIOReturnSuccess, reportLength > 0 else { return }
    let ctrl = Unmanaged<HIDController>.fromOpaque(context).takeUnretainedValue()
    ctrl.handlePenReport(report, length: reportLength)
}

private func touchInputReportCallback(
    _ context: UnsafeMutableRawPointer?,
    _ result: IOReturn,
    _ sender: UnsafeMutableRawPointer?,
    _ type: IOHIDReportType,
    _ reportID: UInt32,
    _ report: UnsafeMutablePointer<UInt8>,
    _ reportLength: CFIndex
) {
    guard let context, result == kIOReturnSuccess, reportLength > 0 else { return }
    let ctrl = Unmanaged<HIDController>.fromOpaque(context).takeUnretainedValue()
    ctrl.handleTouchReport(report, length: reportLength)
}
