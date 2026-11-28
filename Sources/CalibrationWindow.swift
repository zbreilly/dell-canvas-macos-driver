import Foundation
import AppKit
import CoreGraphics

public enum CalibrationMode {
    case stylus
    case touch

    var title: String {
        switch self {
        case .stylus: return "Stylus Calibration"
        case .touch:  return "Touchscreen Calibration"
        }
    }

    var instructionVerb: String {
        switch self {
        case .stylus: return "Tap and lift the center of the crosshair with your stylus"
        case .touch:  return "Tap and lift the center of the crosshair with one finger"
        }
    }
}

/// Interactive full-screen 5-point calibration overlay rendered directly on the Dell Canvas display.
public final class CalibrationWindowController: NSObject {
    public let mode: CalibrationMode
    private let screen: NSScreen
    private let onComplete: (AffineCalibration) -> Void
    private let onCancel: () -> Void

    private var window: CalibrationOverlayWindow!
    private var view: CalibrationOverlayView!

    // 5 target points in normalized [0, 1] top-left screen coordinates
    private let targets: [CGPoint] = [
        CGPoint(x: 0.10, y: 0.10),
        CGPoint(x: 0.90, y: 0.10),
        CGPoint(x: 0.90, y: 0.90),
        CGPoint(x: 0.10, y: 0.90),
        CGPoint(x: 0.50, y: 0.50)
    ]

    private var currentIndex: Int = 0
    private var collectedSamples: [(raw: CGPoint, target: CGPoint)] = []
    private var activePressSamples: [CGPoint] = []
    private var isPressed: Bool = false
    private var finished: Bool = false

    public init(
        mode: CalibrationMode,
        screen: NSScreen,
        onComplete: @escaping (AffineCalibration) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.mode = mode
        self.screen = screen
        self.onComplete = onComplete
        self.onCancel = onCancel
        super.init()
    }

    public func show() {
        let frame = screen.frame
        let win = CalibrationOverlayWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        win.level = .screenSaver
        win.isOpaque = false
        win.backgroundColor = NSColor.black.withAlphaComponent(0.84)
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.ignoresMouseEvents = false
        win.onEscape = { [weak self] in self?.cancel() }

        let overlayView = CalibrationOverlayView(frame: NSRect(origin: .zero, size: frame.size))
        overlayView.mode = mode
        overlayView.targets = targets
        overlayView.currentIndex = 0
        overlayView.statusText = "Point 1 of \(targets.count) — \(mode.instructionVerb)"
        win.contentView = overlayView

        self.window = win
        self.view = overlayView

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(overlayView)
    }

    public func cancel() {
        guard !finished else { return }
        finished = true
        window?.orderOut(nil)
        window = nil
        onCancel()
    }

    /// Feed raw normalized (nx, ny) sensor input from HIDController while calibration is active.
    public func handleRawInput(nx: Double, ny: Double, pressed: Bool) {
        guard !finished, currentIndex < targets.count else { return }

        let rawPt = CGPoint(x: nx, y: ny)
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.finished else { return }
            self.view?.liveRawPoint = rawPt
            self.view?.isLivePressed = pressed

            if pressed {
                self.isPressed = true
                if self.activePressSamples.count < 32 {
                    self.activePressSamples.append(rawPt)
                }
            } else if self.isPressed {
                // Commit sample on tip/finger lift
                self.isPressed = false
                self.commitCurrentTarget()
            }
            self.view?.needsDisplay = true
        }
    }

    private func commitCurrentTarget() {
        guard !activePressSamples.isEmpty, currentIndex < targets.count else { return }

        // Average all samples collected during the press to reject jitter
        let avgX = activePressSamples.reduce(0.0) { $0 + Double($1.x) } / Double(activePressSamples.count)
        let avgY = activePressSamples.reduce(0.0) { $0 + Double($1.y) } / Double(activePressSamples.count)
        activePressSamples.removeAll()

        let target = targets[currentIndex]
        collectedSamples.append((raw: CGPoint(x: avgX, y: avgY), target: target))
        currentIndex += 1
        view?.currentIndex = currentIndex

        if currentIndex < targets.count {
            view?.statusText = "Point \(currentIndex + 1) of \(targets.count) — \(mode.instructionVerb)"
            view?.needsDisplay = true
        } else {
            finishCalibration()
        }
    }

    private func finishCalibration() {
        guard !finished else { return }
        finished = true

        guard let cal = AffineCalibration.fit(samples: collectedSamples) else {
            view?.statusText = "Calibration failed (invalid points). Press Esc to close and try again."
            view?.isError = true
            view?.needsDisplay = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                self?.window?.orderOut(nil)
                self?.window = nil
                self?.onCancel()
            }
            return
        }

        // Compute max residual error in pixels for user confidence
        let w = Double(screen.frame.width)
        let h = Double(screen.frame.height)
        var maxErrPx = 0.0
        for s in collectedSamples {
            let (u, v) = cal.apply(nx: Double(s.raw.x), ny: Double(s.raw.y))
            let err = hypot((u - Double(s.target.x)) * w, (v - Double(s.target.y)) * h)
            maxErrPx = max(maxErrPx, err)
        }

        view?.statusText = String(format: "%@ saved! (Max fit error: %.1f px)", mode.title, maxErrPx)
        view?.isComplete = true
        view?.needsDisplay = true

        onComplete(cal)

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            self?.window?.orderOut(nil)
            self?.window = nil
        }
    }
}

private final class CalibrationOverlayWindow: NSWindow {
    var onEscape: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onEscape?()
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class CalibrationOverlayView: NSView {
    var mode: CalibrationMode = .stylus
    var targets: [CGPoint] = []
    var currentIndex: Int = 0
    var statusText: String = ""
    var liveRawPoint: CGPoint?
    var isLivePressed: Bool = false
    var isComplete: Bool = false
    var isError: Bool = false

    // Use top-left coordinate system so normalized (0,0) is top-left matching CGDisplayBounds & HID sensors
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            (window as? CalibrationOverlayWindow)?.onEscape?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let w = bounds.width
        let h = bounds.height

        // Subtle alignment grid
        NSColor.white.withAlphaComponent(0.06).setStroke()
        let grid = NSBezierPath()
        grid.lineWidth = 1.0
        for i in 1..<10 {
            let gx = w * CGFloat(i) / 10.0
            let gy = h * CGFloat(i) / 10.0
            grid.move(to: NSPoint(x: gx, y: 0))
            grid.line(to: NSPoint(x: gx, y: h))
            grid.move(to: NSPoint(x: 0, y: gy))
            grid.line(to: NSPoint(x: w, y: gy))
        }
        grid.stroke()

        // Completed targets (green rings)
        for idx in 0..<min(currentIndex, targets.count) {
            let pt = NSPoint(x: targets[idx].x * w, y: targets[idx].y * h)
            let ring = NSBezierPath(ovalIn: NSRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20))
            NSColor.systemGreen.withAlphaComponent(0.35).setFill()
            ring.fill()
            NSColor.systemGreen.setStroke()
            ring.lineWidth = 2.0
            ring.stroke()
        }

        // Active crosshair target
        if currentIndex < targets.count {
            let pt = NSPoint(x: targets[currentIndex].x * w, y: targets[currentIndex].y * h)
            let accent = isLivePressed ? NSColor.systemYellow : NSColor.systemCyan

            let outer = NSBezierPath(ovalIn: NSRect(x: pt.x - 28, y: pt.y - 28, width: 56, height: 56))
            accent.withAlphaComponent(0.18).setFill()
            outer.fill()
            accent.setStroke()
            outer.lineWidth = 2.5
            outer.stroke()

            let inner = NSBezierPath(ovalIn: NSRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10))
            accent.setFill()
            inner.fill()

            let cross = NSBezierPath()
            cross.lineWidth = 2.0
            cross.move(to: NSPoint(x: pt.x - 42, y: pt.y))
            cross.line(to: NSPoint(x: pt.x + 42, y: pt.y))
            cross.move(to: NSPoint(x: pt.x, y: pt.y - 42))
            cross.line(to: NSPoint(x: pt.x, y: pt.y + 42))
            NSColor.white.withAlphaComponent(0.9).setStroke()
            cross.stroke()
        }

        // Subtle live raw sensor indicator
        if let raw = liveRawPoint, !isComplete {
            let pt = NSPoint(x: raw.x * w, y: raw.y * h)
            let dot = NSBezierPath(ovalIn: NSRect(x: pt.x - 4, y: pt.y - 4, width: 8, height: 8))
            (isLivePressed ? NSColor.systemYellow : NSColor.white.withAlphaComponent(0.45)).setFill()
            dot.fill()
        }

        // Center instructions banner
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 30, weight: .semibold),
            .foregroundColor: isError ? NSColor.systemRed : (isComplete ? NSColor.systemGreen : NSColor.white)
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.88)
        ]
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.55)
        ]

        let titleStr = NSAttributedString(string: mode.title, attributes: titleAttrs)
        let subStr = NSAttributedString(string: statusText, attributes: subAttrs)
        let hintStr = NSAttributedString(string: "Hold the stylus at your natural drawing angle · Press Esc to cancel", attributes: hintAttrs)

        let bannerY = h * 0.32
        titleStr.draw(at: NSPoint(x: (w - titleStr.size().width) / 2, y: bannerY))
        subStr.draw(at: NSPoint(x: (w - subStr.size().width) / 2, y: bannerY + 46))
        if !isComplete {
            hintStr.draw(at: NSPoint(x: (w - hintStr.size().width) / 2, y: bannerY + 80))
        }
    }
}
