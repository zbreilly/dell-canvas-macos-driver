import Foundation
import AppKit
import CoreGraphics

/// 2D affine calibration mapping raw normalized stylus coordinates (nx, ny) -> calibrated display (u, v).
struct StylusAffineCalibration: Codable, Equatable {
    var a: Double
    var b: Double
    var c: Double
    var d: Double
    var e: Double
    var f: Double

    static let identity = StylusAffineCalibration(a: 1, b: 0, c: 0, d: 0, e: 1, f: 0)

    var isIdentity: Bool {
        abs(a - 1.0) < 1e-6 && abs(b) < 1e-6 && abs(c) < 1e-6 &&
        abs(d) < 1e-6 && abs(e - 1.0) < 1e-6 && abs(f) < 1e-6
    }

    func apply(nx: Double, ny: Double) -> (Double, Double) {
        let u = a * nx + b * ny + c
        let v = d * nx + e * ny + f
        return (min(1.0, max(0.0, u)), min(1.0, max(0.0, v)))
    }

    static func load() -> StylusAffineCalibration {
        guard let data = UserDefaults.standard.data(forKey: "stylusAffineCalibration"),
              let cal = try? JSONDecoder().decode(StylusAffineCalibration.self, from: data) else {
            return .identity
        }
        return cal
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "stylusAffineCalibration")
        }
    }

    /// Least-squares 2D affine fit over >= 3 (raw, target) normalized sample pairs.
    static func fit(samples: [(raw: CGPoint, target: CGPoint)]) -> StylusAffineCalibration? {
        guard samples.count >= 3 else { return nil }

        var sxx = 0.0, sxy = 0.0, sx = 0.0
        var syy = 0.0, sy = 0.0
        let n = Double(samples.count)

        var sxu = 0.0, syu = 0.0, su = 0.0
        var sxv = 0.0, syv = 0.0, sv = 0.0

        for s in samples {
            let x = Double(s.raw.x)
            let y = Double(s.raw.y)
            let u = Double(s.target.x)
            let v = Double(s.target.y)
            sxx += x * x; sxy += x * y; sx += x
            syy += y * y; sy += y
            sxu += x * u; syu += y * u; su += u
            sxv += x * v; syv += y * v; sv += v
        }

        guard let (a, b, c) = solve3x3(sxx, sxy, sx, sxu, sxy, syy, sy, syu, sx, sy, n, su),
              let (d, e, f) = solve3x3(sxx, sxy, sx, sxv, sxy, syy, sy, syv, sx, sy, n, sv),
              a.isFinite, b.isFinite, c.isFinite, d.isFinite, e.isFinite, f.isFinite else {
            return nil
        }
        return StylusAffineCalibration(a: a, b: b, c: c, d: d, e: e, f: f)
    }

    private static func solve3x3(
        _ a11: Double, _ a12: Double, _ a13: Double, _ b1: Double,
        _ a21: Double, _ a22: Double, _ a23: Double, _ b2: Double,
        _ a31: Double, _ a32: Double, _ a33: Double, _ b3: Double
    ) -> (Double, Double, Double)? {
        func det(_ m11: Double, _ m12: Double, _ m13: Double,
                 _ m21: Double, _ m22: Double, _ m23: Double,
                 _ m31: Double, _ m32: Double, _ m33: Double) -> Double {
            m11 * (m22 * m33 - m23 * m32)
            - m12 * (m21 * m33 - m23 * m31)
            + m13 * (m21 * m32 - m22 * m31)
        }
        let D = det(a11, a12, a13, a21, a22, a23, a31, a32, a33)
        guard abs(D) > 1e-9 else { return nil }
        let Dx = det(b1, a12, a13, b2, a22, a23, b3, a32, a33)
        let Dy = det(a11, b1, a13, a21, b2, a23, a31, b3, a33)
        let Dz = det(a11, a12, b1, a21, a22, b2, a31, a32, b3)
        return (Dx / D, Dy / D, Dz / D)
    }
}

/// Interactive full-screen 5-point stylus calibration window displayed on the Dell Canvas monitor.
final class StylusCalibrationWindowController: NSObject {
    private let screen: NSScreen
    private let onComplete: (StylusAffineCalibration, Double) -> Void
    private let onCancel: () -> Void

    private var window: CalOverlayWindow?
    private var view: CalOverlayView?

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

    init(
        screen: NSScreen,
        onComplete: @escaping (StylusAffineCalibration, Double) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.screen = screen
        self.onComplete = onComplete
        self.onCancel = onCancel
        super.init()
    }

    func show() {
        let frame = screen.frame
        let win = CalOverlayWindow(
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
        win.onEscape = { [weak self] in self?.cancel() }

        let v = CalOverlayView(frame: NSRect(origin: .zero, size: frame.size))
        v.targets = targets
        v.currentIndex = 0
        v.statusText = "Point 1 of \(targets.count) — Tap and lift the center of the crosshair with your pen"
        win.contentView = v

        self.window = win
        self.view = v

        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(v)
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        window?.orderOut(nil)
        window = nil
        onCancel()
    }

    /// Receives raw normalized [0, 1] stylus coordinates & press/pressure state from PenScreenMapper.
    func handleRawStylusSample(nx: Double, ny: Double, pressed: Bool, pressure: Double) {
        guard !finished, currentIndex < targets.count else { return }
        let rawPt = CGPoint(x: nx, y: ny)

        DispatchQueue.main.async { [weak self] in
            guard let self, !self.finished else { return }
            self.view?.liveRawPoint = rawPt
            self.view?.livePressure = pressure
            self.view?.isLivePressed = pressed

            if pressed {
                self.isPressed = true
                if self.activePressSamples.count < 32 {
                    self.activePressSamples.append(rawPt)
                }
            } else if self.isPressed {
                self.isPressed = false
                self.commitTarget()
            }
            self.view?.needsDisplay = true
        }
    }

    private func commitTarget() {
        guard !activePressSamples.isEmpty, currentIndex < targets.count else { return }
        let avgX = activePressSamples.reduce(0.0) { $0 + Double($1.x) } / Double(activePressSamples.count)
        let avgY = activePressSamples.reduce(0.0) { $0 + Double($1.y) } / Double(activePressSamples.count)
        activePressSamples.removeAll()

        collectedSamples.append((raw: CGPoint(x: avgX, y: avgY), target: targets[currentIndex]))
        currentIndex += 1
        view?.currentIndex = currentIndex

        if currentIndex < targets.count {
            view?.statusText = "Point \(currentIndex + 1) of \(targets.count) — Tap and lift the center of the crosshair with your pen"
            view?.needsDisplay = true
        } else {
            finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true

        guard let cal = StylusAffineCalibration.fit(samples: collectedSamples) else {
            view?.statusText = "Calibration failed (invalid points). Closing…"
            view?.isError = true
            view?.needsDisplay = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.window?.orderOut(nil)
                self?.window = nil
                self?.onCancel()
            }
            return
        }

        let w = Double(screen.frame.width)
        let h = Double(screen.frame.height)
        var maxErrPx = 0.0
        for s in collectedSamples {
            let (u, v) = cal.apply(nx: Double(s.raw.x), ny: Double(s.raw.y))
            maxErrPx = max(maxErrPx, hypot((u - Double(s.target.x)) * w, (v - Double(s.target.y)) * h))
        }

        view?.statusText = String(format: "Stylus Calibration Saved! (Max fit error: %.1f px)", maxErrPx)
        view?.isComplete = true
        view?.needsDisplay = true

        onComplete(cal, maxErrPx)

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            self?.window?.orderOut(nil)
            self?.window = nil
        }
    }
}

private final class CalOverlayWindow: NSWindow {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }
}

private final class CalOverlayView: NSView {
    var targets: [CGPoint] = []
    var currentIndex: Int = 0
    var statusText: String = ""
    var liveRawPoint: CGPoint?
    var livePressure: Double = 0
    var isLivePressed: Bool = false
    var isComplete: Bool = false
    var isError: Bool = false

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            (window as? CalOverlayWindow)?.onEscape?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let w = bounds.width
        let h = bounds.height

        // Alignment grid
        NSColor.white.withAlphaComponent(0.06).setStroke()
        let grid = NSBezierPath()
        for i in 1..<10 {
            let gx = w * CGFloat(i) / 10.0
            let gy = h * CGFloat(i) / 10.0
            grid.move(to: NSPoint(x: gx, y: 0)); grid.line(to: NSPoint(x: gx, y: h))
            grid.move(to: NSPoint(x: 0, y: gy)); grid.line(to: NSPoint(x: w, y: gy))
        }
        grid.stroke()

        // Completed targets
        for idx in 0..<min(currentIndex, targets.count) {
            let pt = NSPoint(x: targets[idx].x * w, y: targets[idx].y * h)
            let ring = NSBezierPath(ovalIn: NSRect(x: pt.x - 10, y: pt.y - 10, width: 20, height: 20))
            NSColor.systemGreen.withAlphaComponent(0.35).setFill(); ring.fill()
            NSColor.systemGreen.setStroke(); ring.lineWidth = 2.0; ring.stroke()
        }

        // Active crosshair
        if currentIndex < targets.count {
            let pt = NSPoint(x: targets[currentIndex].x * w, y: targets[currentIndex].y * h)
            let accent = isLivePressed ? NSColor.systemYellow : NSColor.systemCyan

            let outer = NSBezierPath(ovalIn: NSRect(x: pt.x - 28, y: pt.y - 28, width: 56, height: 56))
            accent.withAlphaComponent(0.18).setFill(); outer.fill()
            accent.setStroke(); outer.lineWidth = 2.5; outer.stroke()

            let inner = NSBezierPath(ovalIn: NSRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10))
            accent.setFill(); inner.fill()

            let cross = NSBezierPath()
            cross.lineWidth = 2.0
            cross.move(to: NSPoint(x: pt.x - 42, y: pt.y)); cross.line(to: NSPoint(x: pt.x + 42, y: pt.y))
            cross.move(to: NSPoint(x: pt.x, y: pt.y - 42)); cross.line(to: NSPoint(x: pt.x, y: pt.y + 42))
            NSColor.white.withAlphaComponent(0.9).setStroke(); cross.stroke()
        }

        // Live stylus indicator dot
        if let raw = liveRawPoint, !isComplete {
            let pt = NSPoint(x: raw.x * w, y: raw.y * h)
            let dot = NSBezierPath(ovalIn: NSRect(x: pt.x - 5, y: pt.y - 5, width: 10, height: 10))
            (isLivePressed ? NSColor.systemYellow : NSColor.white.withAlphaComponent(0.55)).setFill()
            dot.fill()
        }

        // Text banner
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 30, weight: .semibold),
            .foregroundColor: isError ? NSColor.systemRed : (isComplete ? NSColor.systemGreen : NSColor.white)
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.9)
        ]
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.6)
        ]

        let titleStr = NSAttributedString(string: "Dell Canvas 27 — Stylus Calibration", attributes: titleAttrs)
        let subStr = NSAttributedString(string: statusText, attributes: subAttrs)
        let liveInfo = liveRawPoint.map {
            String(format: "Raw: (%.3f, %.3f)  Pressure: %.2f  Pressed: %@   ·   Press Esc to cancel",
                   Double($0.x), Double($0.y), livePressure, isLivePressed ? "YES" : "no")
        } ?? "Hover your stylus over the screen · Hold at your natural drawing angle · Press Esc to cancel"
        let hintStr = NSAttributedString(string: liveInfo, attributes: hintAttrs)

        let bannerY = h * 0.30
        titleStr.draw(at: NSPoint(x: (w - titleStr.size().width) / 2, y: bannerY))
        subStr.draw(at: NSPoint(x: (w - subStr.size().width) / 2, y: bannerY + 46))
        if !isComplete {
            hintStr.draw(at: NSPoint(x: (w - hintStr.size().width) / 2, y: bannerY + 84))
        }
    }
}
