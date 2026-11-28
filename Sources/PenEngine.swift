import Foundation
import CoreGraphics
import AppKit

/// Configurable action for pen barrel buttons.
public enum BarrelButtonAction: String, CaseIterable, Codable {
    case rightClick = "Right Click"
    case middleClick = "Middle Click (Pan)"
    case undo = "Undo (Cmd+Z)"
    case disabled = "Disabled"
}

/// Abstract event sink so PenEngine and TouchEngine can be unit-tested without posting live CGEvents.
public protocol EventSink: AnyObject {
    func post(_ event: CGEvent)
}

/// Production event sink posting to the macOS HID event tap.
public final class SystemEventSink: EventSink {
    public init() {}
    public func post(_ event: CGEvent) {
        event.post(tap: .cghidEventTap)
    }
}

/// Translates Wacom ISD-V4 PenReport packets into native macOS CGEvent tablet/mouse streams
/// (pressure, tilt, hover, eraser proximity, barrel buttons) and exposes proximity state for palm rejection.
public final class PenEngine {
    public var barrel1Action: BarrelButtonAction = .rightClick
    public var barrel2Action: BarrelButtonAction = .middleClick
    public var pressureGamma: Double = 1.0  // 1.0 = linear; <1 softer, >1 firmer
    public var enabled: Bool = true

    /// Shared proximity tracking for TouchEngine palm rejection.
    public private(set) var isInProximity: Bool = false
    public private(set) var lastProximityTimestamp: TimeInterval = 0

    private let mapper: DisplayMapper
    private let sink: EventSink
    private let eventSource: CGEventSource?

    private var wasTouching = false
    private var wasEraserMode = false
    private var wasBarrel1 = false
    private var wasBarrel2 = false
    private var activeMouseButton: CGMouseButton? = nil

    // Double-click tracking for pen taps
    private var lastTapTime: TimeInterval = 0
    private var lastTapPoint: CGPoint = .zero
    private var clickCount: Int64 = 1

    private let tabletDeviceID: Int64 = 0x4200
    private let systemTabletID: Int64 = 1

    public init(mapper: DisplayMapper, sink: EventSink = SystemEventSink()) {
        self.mapper = mapper
        self.sink = sink
        self.eventSource = CGEventSource(stateID: .hidSystemState)
    }

    public func process(_ report: PenReport, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard enabled else { return }

        let inRange = report.inRange
        let isEraserMode = report.invert || report.eraser

        // Handle proximity enter / leave or pen <-> eraser flip
        if inRange && !isInProximity {
            isInProximity = true
            wasEraserMode = isEraserMode
            lastProximityTimestamp = now
            emitProximity(entering: true, isEraser: isEraserMode)
        } else if inRange && isInProximity && isEraserMode != wasEraserMode {
            // Pen was flipped between nib and eraser while in range
            emitProximity(entering: false, isEraser: wasEraserMode)
            wasEraserMode = isEraserMode
            emitProximity(entering: true, isEraser: isEraserMode)
        } else if !inRange && isInProximity {
            // Release any held buttons before leaving proximity
            let point = mapper.mapPenNormalized(nx: report.normalizedX, ny: report.normalizedY)
            releaseActiveButtons(at: point, report: report)
            isInProximity = false
            lastProximityTimestamp = now
            emitProximity(entering: false, isEraser: wasEraserMode)
            wasTouching = false
            wasBarrel1 = false
            wasBarrel2 = false
            return
        }

        guard inRange else { return }
        lastProximityTimestamp = now

        let point = mapper.mapPenNormalized(nx: report.normalizedX, ny: report.normalizedY)
        let touching = report.isTouchingGlass
        let barrel1 = report.barrelSwitch1
        let barrel2 = report.barrelSwitch2

        // Handle barrel button triggers on rising/falling edge
        handleBarrelButton(pressed: barrel1, wasPressed: &wasBarrel1, action: barrel1Action, at: point, report: report)
        handleBarrelButton(pressed: barrel2, wasPressed: &wasBarrel2, action: barrel2Action, at: point, report: report)

        // If a barrel button is currently holding right/middle drag, update its drag position
        if let held = activeMouseButton, held != .left {
            let dragType: CGEventType = (held == .right) ? .rightMouseDragged : .otherMouseDragged
            emitPointerEvent(type: dragType, button: held, at: point, report: report, clickState: 1)
            wasTouching = touching
            return
        }

        // Primary tip / eraser drawing state machine
        if touching && !wasTouching {
            let dt = now - lastTapTime
            let dist = hypot(point.x - lastTapPoint.x, point.y - lastTapPoint.y)
            if dt <= 0.4 && dist <= 12.0 {
                clickCount = min(clickCount + 1, 3)
            } else {
                clickCount = 1
            }
            lastTapTime = now
            lastTapPoint = point
            activeMouseButton = .left
            emitPointerEvent(type: .leftMouseDown, button: .left, at: point, report: report, clickState: clickCount)
        } else if touching && wasTouching {
            emitPointerEvent(type: .leftMouseDragged, button: .left, at: point, report: report, clickState: clickCount)
        } else if !touching && wasTouching {
            activeMouseButton = nil
            emitPointerEvent(type: .leftMouseUp, button: .left, at: point, report: report, clickState: clickCount)
        } else {
            // Hovering in proximity
            emitPointerEvent(type: .mouseMoved, button: .left, at: point, report: report, clickState: 0)
        }

        wasTouching = touching
    }

    private func handleBarrelButton(
        pressed: Bool,
        wasPressed: inout Bool,
        action: BarrelButtonAction,
        at point: CGPoint,
        report: PenReport
    ) {
        if pressed && !wasPressed {
            wasPressed = true
            switch action {
            case .rightClick:
                activeMouseButton = .right
                emitPointerEvent(type: .rightMouseDown, button: .right, at: point, report: report, clickState: 1)
            case .middleClick:
                activeMouseButton = .center
                emitPointerEvent(type: .otherMouseDown, button: .center, at: point, report: report, clickState: 1)
            case .undo:
                emitShortcut(keyCode: 6, flags: .maskCommand) // Cmd+Z
            case .disabled:
                break
            }
        } else if !pressed && wasPressed {
            wasPressed = false
            switch action {
            case .rightClick:
                if activeMouseButton == .right { activeMouseButton = nil }
                emitPointerEvent(type: .rightMouseUp, button: .right, at: point, report: report, clickState: 1)
            case .middleClick:
                if activeMouseButton == .center { activeMouseButton = nil }
                emitPointerEvent(type: .otherMouseUp, button: .center, at: point, report: report, clickState: 1)
            case .undo, .disabled:
                break
            }
        }
    }

    private func releaseActiveButtons(at point: CGPoint, report: PenReport) {
        if wasTouching {
            emitPointerEvent(type: .leftMouseUp, button: .left, at: point, report: report, clickState: clickCount)
        }
        if wasBarrel1 && barrel1Action == .rightClick {
            emitPointerEvent(type: .rightMouseUp, button: .right, at: point, report: report, clickState: 1)
        } else if wasBarrel1 && barrel1Action == .middleClick {
            emitPointerEvent(type: .otherMouseUp, button: .center, at: point, report: report, clickState: 1)
        }
        if wasBarrel2 && barrel2Action == .rightClick {
            emitPointerEvent(type: .rightMouseUp, button: .right, at: point, report: report, clickState: 1)
        } else if wasBarrel2 && barrel2Action == .middleClick {
            emitPointerEvent(type: .otherMouseUp, button: .center, at: point, report: report, clickState: 1)
        }
        activeMouseButton = nil
    }

    private func emitProximity(entering: Bool, isEraser: Bool) {
        guard let event = CGEvent(source: eventSource) else { return }
        event.type = .tabletProximity
        event.setIntegerValueField(.tabletProximityEventVendorID, value: Int64(DellCanvasUSB.wacomVendorID))
        event.setIntegerValueField(.tabletProximityEventTabletID, value: Int64(DellCanvasUSB.wacomISDV4ProductID))
        event.setIntegerValueField(.tabletProximityEventPointerID, value: isEraser ? 2 : 1)
        event.setIntegerValueField(.tabletProximityEventDeviceID, value: tabletDeviceID)
        event.setIntegerValueField(.tabletProximityEventSystemTabletID, value: systemTabletID)
        event.setIntegerValueField(.tabletProximityEventVendorPointerType, value: isEraser ? 0x080a : 0x0802)
        event.setIntegerValueField(.tabletProximityEventVendorUniqueID, value: 0x420001)
        // Capability mask: pressure + tiltX + tiltY + buttons + Z
        event.setIntegerValueField(.tabletProximityEventCapabilityMask, value: 0x0fff)
        // NSEvent.PointingDeviceType: 1 = pen, 3 = eraser
        event.setIntegerValueField(.tabletProximityEventPointerType, value: isEraser ? 3 : 1)
        event.setIntegerValueField(.tabletProximityEventEnterProximity, value: entering ? 1 : 0)
        sink.post(event)
    }

    private func emitPointerEvent(
        type: CGEventType,
        button: CGMouseButton,
        at point: CGPoint,
        report: PenReport,
        clickState: Int64
    ) {
        guard let event = CGEvent(
            mouseEventSource: eventSource,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else { return }

        // CRITICAL per Apple docs: set subtype to TabletPoint BEFORE setting tablet fields.
        event.setIntegerValueField(.mouseEventSubtype, value: Int64(CGEventMouseSubtype.tabletPoint.rawValue))
        if clickState > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
        }

        let pressure: Double
        if report.isTouchingGlass {
            let rawP = max(report.normalizedPressure, 0.001)
            pressure = pressureGamma == 1.0 ? rawP : pow(rawP, pressureGamma)
        } else {
            pressure = 0.0
        }

        var buttonMask: Int64 = 0
        if report.tipSwitch || report.eraser { buttonMask |= 1 << 0 }
        if report.barrelSwitch1 { buttonMask |= 1 << 1 }
        if report.barrelSwitch2 { buttonMask |= 1 << 2 }

        event.setIntegerValueField(.tabletEventPointX, value: Int64(report.rawX))
        event.setIntegerValueField(.tabletEventPointY, value: Int64(report.rawY))
        event.setIntegerValueField(.tabletEventPointZ, value: Int64(report.hoverDistance))
        event.setIntegerValueField(.tabletEventPointButtons, value: buttonMask)
        event.setDoubleValueField(.tabletEventPointPressure, value: pressure)
        event.setDoubleValueField(.tabletEventTiltX, value: report.normalizedTiltX)
        event.setDoubleValueField(.tabletEventTiltY, value: report.normalizedTiltY)
        event.setIntegerValueField(.tabletEventDeviceID, value: tabletDeviceID)

        sink.post(event)
    }

    private func emitShortcut(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        sink.post(down)
        sink.post(up)
    }
}
