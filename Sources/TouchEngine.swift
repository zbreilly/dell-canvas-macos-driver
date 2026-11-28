import Foundation
import CoreGraphics

/// Configurable mode for Dell Canvas Totem dial rotation.
public enum TotemDialMode: String, CaseIterable, Codable {
    case scroll = "Scroll"
    case zoom = "Zoom (Cmd +/-)"
    case brushSize = "Brush Size ([ / ])"
    case disabled = "Disabled"
}

/// Translates CoolTouch 10-point multi-touch reports (and Dell Canvas Totem dial reports)
/// into macOS pointer clicks, drags, 2-finger smooth scroll, pinch-to-zoom, 3-finger swipes,
/// with automatic palm rejection while the Wacom pen is in proximity.
public final class TouchEngine {
    public var enabled: Bool = true
    public var palmRejectionEnabled: Bool = true
    public var palmRejectionCooldown: TimeInterval = 0.40
    public var naturalScrolling: Bool = true
    public var longPressRightClick: Bool = true
    public var threeFingerGestures: Bool = true
    public var totemMode: TotemDialMode = .scroll

    public var dragDeadzone: CGFloat = 8.0
    public var longPressDuration: TimeInterval = 0.55
    public var scrollSensitivity: Double = 1.0
    public var pinchStepThreshold: CGFloat = 28.0

    /// Height (in points) from the top of the target display treated as the macOS Menu Bar zone.
    /// Touches landing here press down immediately so macOS menu bar items open reliably and support slide-to-select.
    public var menuBarZoneHeight: CGFloat = 36.0

    /// Delay between synthetic mouseDown and mouseUp for taps (macOS menus/buttons can ignore 0ms down+up pairs).
    /// Set to 0 in synchronous unit tests.
    public var tapReleaseDelay: TimeInterval = 0.03

    private let mapper: DisplayMapper
    private let penEngine: PenEngine
    private let sink: EventSink
    private let eventSource: CGEventSource?

    private enum GestureState {
        case idle
        case singlePending(id: UInt8, startPoint: CGPoint, currentPoint: CGPoint, startTime: TimeInterval)
        case singleDragging(id: UInt8, lastPoint: CGPoint, eventNumber: Int64)
        case twoFinger(
            startTime: TimeInterval,
            lastCentroid: CGPoint,
            lastSpan: CGFloat,
            totalMove: CGFloat,
            accumPinch: CGFloat,
            didEmitGesture: Bool
        )
        case threeFinger(startCentroid: CGPoint, triggered: Bool)
        case consumed
    }

    private var state: GestureState = .idle
    private var lastTapTime: TimeInterval = 0
    private var lastTapPoint: CGPoint = .zero
    private var tapCount: Int64 = 1
    private var nextEventNumber: Int64 = 100

    // Totem dial accumulator
    private var totemAccumRotation: Int = 0
    private var totemWasPressed: Bool = false

    public init(mapper: DisplayMapper, penEngine: PenEngine, sink: EventSink = SystemEventSink()) {
        self.mapper = mapper
        self.penEngine = penEngine
        self.sink = sink
        self.eventSource = CGEventSource(stateID: .hidSystemState)
    }

    public func process(_ frame: TouchFrame, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard enabled else { return }

        // Palm rejection: ignore/cancel touch while Wacom pen is in range or within cooldown
        if palmRejectionEnabled {
            let penActive = penEngine.isInProximity || (now - penEngine.lastProximityTimestamp) < palmRejectionCooldown
            if penActive {
                cancelActiveGesture()
                return
            }
        }

        let contacts = frame.activeContacts
        let count = contacts.count

        if count == 0 {
            handleAllFingersUp(now: now)
            return
        }

        switch count {
        case 1:
            let c = contacts[0]
            let pt = mapper.mapTouchNormalized(nx: c.normalizedX, ny: c.normalizedY)
            handleOneFinger(id: c.id, point: pt, now: now)

        case 2:
            let p0 = mapper.mapTouchNormalized(nx: contacts[0].normalizedX, ny: contacts[0].normalizedY)
            let p1 = mapper.mapTouchNormalized(nx: contacts[1].normalizedX, ny: contacts[1].normalizedY)
            handleTwoFingers(p0: p0, p1: p1, now: now)

        default:
            let pts = contacts.prefix(3).map { mapper.mapTouchNormalized(nx: $0.normalizedX, ny: $0.normalizedY) }
            let centroid = CGPoint(
                x: pts.reduce(0) { $0 + $1.x } / CGFloat(pts.count),
                y: pts.reduce(0) { $0 + $1.y } / CGFloat(pts.count)
            )
            handleThreeFingers(centroid: centroid)
        }
    }

    public func processTotem(_ report: TotemReport) {
        guard enabled, totemMode != .disabled else { return }

        if report.rotationDelta != 0 {
            totemAccumRotation += Int(report.rotationDelta)
            switch totemMode {
            case .scroll:
                let delta = Int32(report.rotationDelta) * 2
                emitScroll(deltaY: delta, deltaX: 0)
                totemAccumRotation = 0
            case .zoom:
                let step = 12
                while totemAccumRotation >= step {
                    emitKey(keyCode: 24, flags: .maskCommand)
                    totemAccumRotation -= step
                }
                while totemAccumRotation <= -step {
                    emitKey(keyCode: 27, flags: .maskCommand)
                    totemAccumRotation += step
                }
            case .brushSize:
                let step = 10
                while totemAccumRotation >= step {
                    emitKey(keyCode: 30, flags: [])
                    totemAccumRotation -= step
                }
                while totemAccumRotation <= -step {
                    emitKey(keyCode: 33, flags: [])
                    totemAccumRotation += step
                }
            case .disabled:
                break
            }
        }

        if report.buttonPressed && !totemWasPressed {
            totemWasPressed = true
            switch totemMode {
            case .brushSize, .zoom:
                emitKey(keyCode: 6, flags: .maskCommand)
            case .scroll:
                emitKey(keyCode: 49, flags: [])
            case .disabled:
                break
            }
        } else if !report.buttonPressed {
            totemWasPressed = false
        }
    }

    public func cancelActiveGesture() {
        if case .singleDragging(_, let lastPoint, let evNum) = state {
            emitMouse(type: .leftMouseUp, button: .left, at: lastPoint, clickState: 1, eventNumber: evNum)
        }
        state = .idle
    }

    private func isInMenuBarZone(_ point: CGPoint) -> Bool {
        guard let bounds = mapper.targetDisplay?.bounds else { return false }
        let localY = point.y - bounds.origin.y
        return localY >= 0 && localY <= menuBarZoneHeight
    }

    private func allocEventNumber() -> Int64 {
        nextEventNumber += 1
        return nextEventNumber
    }

    // MARK: - Single Finger

    private func handleOneFinger(id: UInt8, point: CGPoint, now: TimeInterval) {
        switch state {
        case .idle:
            // Move cursor onto the target display first
            emitMouse(type: .mouseMoved, button: .left, at: point, clickState: 0, eventNumber: 0)

            // In the top menu bar zone, press immediately so macOS menu bar & NSStatusBar items
            // activate reliably on secondary displays (and allow sliding down into menus!).
            if isInMenuBarZone(point) {
                let evNum = allocEventNumber()
                emitMouse(type: .leftMouseDown, button: .left, at: point, clickState: 1, eventNumber: evNum)
                state = .singleDragging(id: id, lastPoint: point, eventNumber: evNum)
            } else {
                state = .singlePending(id: id, startPoint: point, currentPoint: point, startTime: now)
            }

        case .singlePending(let startID, let startPt, _, let startTime):
            let dist = hypot(point.x - startPt.x, point.y - startPt.y)
            if id != startID {
                state = .singlePending(id: id, startPoint: point, currentPoint: point, startTime: now)
                return
            }
            if dist >= dragDeadzone {
                let evNum = allocEventNumber()
                emitMouse(type: .leftMouseDown, button: .left, at: startPt, clickState: 1, eventNumber: evNum)
                emitMouse(type: .leftMouseDragged, button: .left, at: point, clickState: 1, eventNumber: evNum)
                state = .singleDragging(id: id, lastPoint: point, eventNumber: evNum)
            } else if longPressRightClick && (now - startTime) >= longPressDuration {
                emitClickPair(button: .right, at: startPt, clickState: 1)
                state = .consumed
            } else {
                state = .singlePending(id: startID, startPoint: startPt, currentPoint: point, startTime: startTime)
            }

        case .singleDragging(let dragID, _, let evNum):
            if id == dragID {
                emitMouse(type: .leftMouseDragged, button: .left, at: point, clickState: 1, eventNumber: evNum)
                state = .singleDragging(id: dragID, lastPoint: point, eventNumber: evNum)
            }

        case .twoFinger, .threeFinger, .consumed:
            state = .consumed
        }
    }

    // MARK: - Two Fingers (Scroll, Pinch-to-Zoom, 2-Finger Tap Right-Click)

    private func handleTwoFingers(p0: CGPoint, p1: CGPoint, now: TimeInterval) {
        let centroid = CGPoint(x: (p0.x + p1.x) * 0.5, y: (p0.y + p1.y) * 0.5)
        let span = hypot(p1.x - p0.x, p1.y - p0.y)

        switch state {
        case .idle, .singlePending:
            emitMouse(type: .mouseMoved, button: .left, at: centroid, clickState: 0, eventNumber: 0)
            state = .twoFinger(
                startTime: now,
                lastCentroid: centroid,
                lastSpan: span,
                totalMove: 0,
                accumPinch: 0,
                didEmitGesture: false
            )

        case .singleDragging(_, let lastPoint, let evNum):
            emitMouse(type: .leftMouseUp, button: .left, at: lastPoint, clickState: 1, eventNumber: evNum)
            state = .twoFinger(
                startTime: now,
                lastCentroid: centroid,
                lastSpan: span,
                totalMove: 0,
                accumPinch: 0,
                didEmitGesture: false
            )

        case .twoFinger(let startTime, let lastCentroid, let lastSpan, var totalMove, var accumPinch, var didEmitGesture):
            let dx = centroid.x - lastCentroid.x
            let dy = centroid.y - lastCentroid.y
            let moveDist = hypot(dx, dy)
            let dSpan = span - lastSpan
            totalMove += moveDist
            accumPinch += dSpan

            if abs(accumPinch) >= pinchStepThreshold && abs(dSpan) >= moveDist * 0.6 {
                if accumPinch > 0 {
                    emitKey(keyCode: 24, flags: .maskCommand)
                    accumPinch -= pinchStepThreshold
                } else {
                    emitKey(keyCode: 27, flags: .maskCommand)
                    accumPinch += pinchStepThreshold
                }
                didEmitGesture = true
            } else if moveDist >= 1.0 {
                let dir: Double = naturalScrolling ? 1.0 : -1.0
                let sy = Int32((Double(dy) * scrollSensitivity * dir).rounded())
                let sx = Int32((Double(dx) * scrollSensitivity * dir).rounded())
                if sy != 0 || sx != 0 {
                    emitScroll(deltaY: sy, deltaX: sx)
                    didEmitGesture = true
                }
            }

            state = .twoFinger(
                startTime: startTime,
                lastCentroid: centroid,
                lastSpan: span,
                totalMove: totalMove,
                accumPinch: accumPinch,
                didEmitGesture: didEmitGesture
            )

        case .threeFinger, .consumed:
            state = .consumed
        }
    }

    // MARK: - Three Fingers (Mission Control / App Exposé / Switch Spaces)

    private func handleThreeFingers(centroid: CGPoint) {
        guard threeFingerGestures else {
            cancelActiveGesture()
            state = .consumed
            return
        }

        switch state {
        case .idle, .singlePending, .twoFinger:
            state = .threeFinger(startCentroid: centroid, triggered: false)

        case .singleDragging(_, let lastPoint, let evNum):
            emitMouse(type: .leftMouseUp, button: .left, at: lastPoint, clickState: 1, eventNumber: evNum)
            state = .threeFinger(startCentroid: centroid, triggered: false)

        case .threeFinger(let start, let triggered):
            guard !triggered else { return }
            let dx = centroid.x - start.x
            let dy = centroid.y - start.y
            if dy < -65 {
                emitKey(keyCode: 126, flags: .maskControl)
                state = .threeFinger(startCentroid: start, triggered: true)
            } else if dy > 65 {
                emitKey(keyCode: 125, flags: .maskControl)
                state = .threeFinger(startCentroid: start, triggered: true)
            } else if dx < -75 {
                emitKey(keyCode: 124, flags: .maskControl)
                state = .threeFinger(startCentroid: start, triggered: true)
            } else if dx > 75 {
                emitKey(keyCode: 123, flags: .maskControl)
                state = .threeFinger(startCentroid: start, triggered: true)
            }

        case .consumed:
            break
        }
    }

    // MARK: - Lift

    private func handleAllFingersUp(now: TimeInterval) {
        switch state {
        case .singlePending(_, let startPt, _, let startTime):
            if (now - startTime) <= 0.50 {
                let dt = now - lastTapTime
                let dist = hypot(startPt.x - lastTapPoint.x, startPt.y - lastTapPoint.y)
                if dt <= 0.38 && dist <= 24.0 {
                    tapCount = min(tapCount + 1, 3)
                } else {
                    tapCount = 1
                }
                lastTapTime = now
                lastTapPoint = startPt
                emitClickPair(button: .left, at: startPt, clickState: tapCount)
            }

        case .singleDragging(_, let lastPoint, let evNum):
            emitMouse(type: .leftMouseUp, button: .left, at: lastPoint, clickState: 1, eventNumber: evNum)

        case .twoFinger(let startTime, let lastCentroid, _, let totalMove, _, let didEmitGesture):
            if !didEmitGesture && (now - startTime) <= 0.28 && totalMove < 16.0 {
                emitClickPair(button: .right, at: lastCentroid, clickState: 1)
            }

        case .idle, .threeFinger, .consumed:
            break
        }

        state = .idle
    }

    // MARK: - Event Helpers

    private func emitClickPair(button: CGMouseButton, at point: CGPoint, clickState: Int64) {
        let evNum = allocEventNumber()
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp

        emitMouse(type: downType, button: button, at: point, clickState: clickState, eventNumber: evNum)
        if tapReleaseDelay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + tapReleaseDelay) { [weak self] in
                self?.emitMouse(type: upType, button: button, at: point, clickState: clickState, eventNumber: evNum)
            }
        } else {
            emitMouse(type: upType, button: button, at: point, clickState: clickState, eventNumber: evNum)
        }
    }

    private func emitMouse(
        type: CGEventType,
        button: CGMouseButton,
        at point: CGPoint,
        clickState: Int64,
        eventNumber: Int64
    ) {
        guard let event = CGEvent(
            mouseEventSource: eventSource,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else { return }
        if clickState > 0 {
            event.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        if eventNumber > 0 {
            event.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        }
        sink.post(event)
    }

    private func emitScroll(deltaY: Int32, deltaX: Int32) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        ) else { return }
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        sink.post(event)
    }

    private func emitKey(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        sink.post(down)
        sink.post(up)
    }
}
