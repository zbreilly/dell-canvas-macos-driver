import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

/// Remaps native DriverKit stylus events (`kCGEventMouseSubtypeTabletPoint`) from macOS's
/// default Main Display coordinate space onto the selected Dell Canvas display (`Dell KV2718D`),
/// applies optional 5-point affine calibration, and supports live calibration capture & telemetry.
final class PenScreenMapper {
    var enabled: Bool = true
    var targetBounds: CGRect = .zero
    var sourceBounds: CGRect = .zero
    var calibration: StylusAffineCalibration = .identity

    /// When non-nil, swallows pen events and forwards raw normalized samples to the calibration overlay.
    var calibrationHandler: ((_ nx: Double, _ ny: Double, _ pressed: Bool, _ pressure: Double) -> Void)?

    var onStatusChanged: ((Bool, String) -> Void)?
    var onTelemetry: ((String) -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var lastTelemetryPush: TimeInterval = 0
    private var lastTabletEventTime: TimeInterval = 0
    private var syntheticButtonDown: Bool = false

    var isRunning: Bool { eventTap != nil }

    func updateBounds(source: CGRect, target: CGRect) {
        sourceBounds = source
        targetBounds = target
    }

    @discardableResult
    func start(promptForAccessibility: Bool = false) -> Bool {
        if eventTap != nil {
            onStatusChanged?(true, "Active — remapping stylus onto Dell Canvas")
            return true
        }

        if promptForAccessibility {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }

        guard AXIsProcessTrusted() else {
            onStatusChanged?(false, "Needs Accessibility permission in System Settings → Privacy & Security → Accessibility")
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDragged.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDragged.rawValue) |
            (1 << CGEventType.otherMouseUp.rawValue) |
            (1 << CGEventType.tabletPointer.rawValue) |
            (1 << CGEventType.tabletProximity.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: penRemapTapCallback,
            userInfo: userInfo
        ) else {
            onStatusChanged?(false, "Failed to create CGEvent tap — verify Accessibility permission")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        onStatusChanged?(true, "Active — remapping stylus onto Dell Canvas")
        return true
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            eventTap = nil
            runLoopSource = nil
        }
        onStatusChanged?(false, "Paused")
    }

    fileprivate func handleTapEvent(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard enabled,
              sourceBounds.width > 0, sourceBounds.height > 0,
              targetBounds.width > 0, targetBounds.height > 0 else {
            return Unmanaged.passUnretained(event)
        }

        if type == .tabletProximity {
            lastTabletEventTime = ProcessInfo.processInfo.systemUptime
            return Unmanaged.passUnretained(event)
        }

        let subtype = event.getIntegerValueField(.mouseEventSubtype)
        let pressure = event.getDoubleValueField(.tabletEventPointPressure)
        let buttons = event.getIntegerValueField(.tabletEventPointButtons)
        let now = ProcessInfo.processInfo.systemUptime

        // Detect stylus events robustly:
        //  - explicit .tabletPointer event
        //  - mouse event with kCGEventMouseSubtypeTabletPoint (1)
        //  - or mouse button down/drag/up arriving right after a tablet event while still inside sourceBounds
        let isExplicitTablet = (type == .tabletPointer) || (subtype == Int64(CGEventMouseSubtype.tabletPoint.rawValue))
        if isExplicitTablet {
            lastTabletEventTime = now
        }

        let isRecentPenClick = !isExplicitTablet &&
            (now - lastTabletEventTime < 0.08) &&
            (type == .leftMouseDown || type == .leftMouseDragged || type == .leftMouseUp ||
             type == .rightMouseDown || type == .rightMouseDragged || type == .rightMouseUp) &&
            sourceBounds.contains(event.location)

        guard isExplicitTablet || isRecentPenClick else {
            return Unmanaged.passUnretained(event)
        }

        let loc = event.location
        let rawNx = min(1.0, max(0.0, (loc.x - sourceBounds.origin.x) / sourceBounds.width))
        let rawNy = min(1.0, max(0.0, (loc.y - sourceBounds.origin.y) / sourceBounds.height))

        let isButtonDownEvent = (type == .leftMouseDown || type == .leftMouseDragged)
        let isPressed = isButtonDownEvent || (buttons & 1) != 0 || pressure > 0.005

        // Throttle live UI telemetry to ~15 Hz
        if now - lastTelemetryPush >= 0.065 {
            lastTelemetryPush = now
            let info = String(
                format: "type=%d sub=%lld btn=%lld p=%.2f raw=(%.3f,%.3f)",
                type.rawValue, subtype, buttons, pressure, rawNx, rawNy
            )
            DispatchQueue.main.async { [weak self] in
                self?.onTelemetry?(info)
            }
        }

        // Calibration mode: forward raw coordinates to overlay and swallow clicks
        if let calHandler = calibrationHandler {
            calHandler(rawNx, rawNy, isPressed, pressure)
            return nil
        }

        // Apply 5-point affine calibration and map onto Dell Canvas bounds
        let (calX, calY) = calibration.apply(nx: rawNx, ny: rawNy)
        let mappedX = min(targetBounds.maxX - 1.0, max(targetBounds.origin.x + 1.0, targetBounds.origin.x + calX * targetBounds.width))
        let mappedY = min(targetBounds.maxY - 1.0, max(targetBounds.origin.y + 1.0, targetBounds.origin.y + calY * targetBounds.height))
        let mappedPt = CGPoint(x: mappedX, y: mappedY)

        event.location = mappedPt
        // Clear cached window-under-pointer IDs so WindowServer hit-tests the window on Dell KV2718D!
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 0)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: 0)

        // Fallback: if macOS delivered a stylus hover/move with pressure > 0 or tip button bit set
        // without promoting it to leftMouseDown/leftMouseDragged, promote the event type cleanly!
        if type == .mouseMoved {
            if isPressed && !syntheticButtonDown {
                syntheticButtonDown = true
                event.type = .leftMouseDown
                event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
                event.setIntegerValueField(.mouseEventClickState, value: 1)
            } else if isPressed && syntheticButtonDown {
                event.type = .leftMouseDragged
                event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
            } else if !isPressed && syntheticButtonDown {
                syntheticButtonDown = false
                event.type = .leftMouseUp
                event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
            }
        } else if type == .leftMouseDown || type == .leftMouseDragged {
            syntheticButtonDown = true
        } else if type == .leftMouseUp {
            syntheticButtonDown = false
        }

        return Unmanaged.passUnretained(event)
    }
}

private func penRemapTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    let mapper = Unmanaged<PenScreenMapper>.fromOpaque(userInfo).takeUnretainedValue()
    return mapper.handleTapEvent(proxy: proxy, type: type, event: event)
}
