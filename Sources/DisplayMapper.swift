import Foundation
import CoreGraphics
import AppKit

/// Represents a connected display that the Dell Canvas input can be mapped onto.
public struct DisplayInfo: Equatable, Hashable {
    public let id: CGDirectDisplayID
    public let name: String
    public let vendorID: UInt32
    public let modelID: UInt32
    public let bounds: CGRect
    public let rotation: Double
    public let isMain: Bool

    public var isDellCanvas: Bool {
        // Dell KV2718D (Dell Canvas 27): vendor 0x10ac (Dell), model 0x410c
        if vendorID == 0x10ac && modelID == 0x410c { return true }
        let lower = name.lowercased()
        return lower.contains("kv2718") || lower.contains("canvas")
    }

    public var summary: String {
        "\(name) (\(Int(bounds.width))x\(Int(bounds.height)) @ \(Int(bounds.origin.x)),\(Int(bounds.origin.y)))"
    }
}

/// 2D affine calibration transform mapping raw normalized sensor coordinates (x, y) in [0, 1]
/// to calibrated normalized display coordinates (u, v) in [0, 1]:
///   u = a*x + b*y + c
///   v = d*x + e*y + f
/// Compensates for offset/parallax, bezel scaling, and slight rotation/skew.
public struct AffineCalibration: Codable, Equatable {
    public var a: Double
    public var b: Double
    public var c: Double
    public var d: Double
    public var e: Double
    public var f: Double

    public static let identity = AffineCalibration(a: 1, b: 0, c: 0, d: 0, e: 1, f: 0)

    public init(a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
        self.e = e
        self.f = f
    }

    public var isIdentity: Bool {
        abs(a - 1.0) < 1e-6 && abs(b) < 1e-6 && abs(c) < 1e-6 &&
        abs(d) < 1e-6 && abs(e - 1.0) < 1e-6 && abs(f) < 1e-6
    }

    public func apply(nx: Double, ny: Double) -> (Double, Double) {
        let u = a * nx + b * ny + c
        let v = d * nx + e * ny + f
        return (min(1.0, max(0.0, u)), min(1.0, max(0.0, v)))
    }

    /// Least-squares fit of a 2D affine transform from >= 3 (raw, target) normalized point pairs.
    /// Returns nil if the sample points are collinear / degenerate.
    public static func fit(samples: [(raw: CGPoint, target: CGPoint)]) -> AffineCalibration? {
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

            sxx += x * x
            sxy += x * y
            sx  += x
            syy += y * y
            sy  += y

            sxu += x * u
            syu += y * u
            su  += u

            sxv += x * v
            syv += y * v
            sv  += v
        }

        guard let (a, b, c) = solve3x3(
            sxx, sxy, sx, sxu,
            sxy, syy, sy, syu,
            sx,  sy,  n,  su
        ), let (d, e, f) = solve3x3(
            sxx, sxy, sx, sxv,
            sxy, syy, sy, syv,
            sx,  sy,  n,  sv
        ) else {
            return nil
        }

        // Sanity guard against wildly inverted/broken taps
        guard a.isFinite, b.isFinite, c.isFinite, d.isFinite, e.isFinite, f.isFinite else {
            return nil
        }
        return AffineCalibration(a: a, b: b, c: c, d: d, e: e, f: f)
    }

    /// Solves a 3x3 linear system using Cramer's rule.
    private static func solve3x3(
        _ a11: Double, _ a12: Double, _ a13: Double, _ b1: Double,
        _ a21: Double, _ a22: Double, _ a23: Double, _ b2: Double,
        _ a31: Double, _ a32: Double, _ a33: Double, _ b3: Double
    ) -> (Double, Double, Double)? {
        func det(
            _ m11: Double, _ m12: Double, _ m13: Double,
            _ m21: Double, _ m22: Double, _ m23: Double,
            _ m31: Double, _ m32: Double, _ m33: Double
        ) -> Double {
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

/// Maps normalized [0, 1] digitizer coordinates onto the target display's global CGDisplayBounds.
public final class DisplayMapper {
    public private(set) var displays: [DisplayInfo] = []
    public private(set) var targetDisplay: DisplayInfo?
    public var preferredDisplayID: CGDirectDisplayID?
    public var penCalibration: AffineCalibration = .identity
    public var touchCalibration: AffineCalibration = .identity
    public var onDisplaysChanged: (([DisplayInfo], DisplayInfo?) -> Void)?

    private var callbackRegistered = false

    public init() {
        refreshDisplays()
    }

    deinit {
        stopObserving()
    }

    public func startObserving() {
        guard !callbackRegistered else { return }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let err = CGDisplayRegisterReconfigurationCallback(displayReconfigCallback, userInfo)
        if err == .success {
            callbackRegistered = true
        }
    }

    public func stopObserving() {
        guard callbackRegistered else { return }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(displayReconfigCallback, userInfo)
        callbackRegistered = false
    }

    public func refreshDisplays() {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else {
            displays = []
            targetDisplay = nil
            return
        }

        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)

        let screensByID: [CGDirectDisplayID: NSScreen] = Dictionary(
            uniqueKeysWithValues: NSScreen.screens.compactMap { screen in
                guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return (CGDirectDisplayID(num.uint32Value), screen)
            }
        )

        var result: [DisplayInfo] = []
        for id in ids {
            let bounds = CGDisplayBounds(id)
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            let rotation = CGDisplayRotation(id)
            let isMain = CGDisplayIsMain(id) != 0
            let name = screensByID[id]?.localizedName ?? String(format: "Display 0x%04x:0x%04x", vendor, model)
            result.append(DisplayInfo(
                id: id,
                name: name,
                vendorID: vendor,
                modelID: model,
                bounds: bounds,
                rotation: rotation,
                isMain: isMain
            ))
        }

        displays = result
        selectTargetDisplay()
        onDisplaysChanged?(displays, targetDisplay)
    }

    public func setTargetDisplay(id: CGDirectDisplayID) {
        preferredDisplayID = id
        selectTargetDisplay()
        onDisplaysChanged?(displays, targetDisplay)
    }

    /// Returns the NSScreen corresponding to the currently selected target display.
    public func targetNSScreen() -> NSScreen? {
        guard let targetID = targetDisplay?.id else { return NSScreen.main }
        return NSScreen.screens.first { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDirectDisplayID(num.uint32Value) == targetID
        }
    }

    private func selectTargetDisplay() {
        if let pref = preferredDisplayID, let match = displays.first(where: { $0.id == pref }) {
            targetDisplay = match
            return
        }
        if let canvas = displays.first(where: { $0.isDellCanvas }) {
            targetDisplay = canvas
            return
        }
        targetDisplay = displays.first(where: { !$0.isMain }) ?? displays.first
    }

    /// Maps normalized pen coordinates using penCalibration onto target display bounds.
    public func mapPenNormalized(nx: Double, ny: Double) -> CGPoint {
        mapNormalized(nx: nx, ny: ny, calibration: penCalibration)
    }

    /// Maps normalized touch coordinates using touchCalibration onto target display bounds.
    public func mapTouchNormalized(nx: Double, ny: Double) -> CGPoint {
        mapNormalized(nx: nx, ny: ny, calibration: touchCalibration)
    }

    /// Maps normalized digitizer coordinates (nx, ny in 0...1, top-left origin) into global CGEvent screen points.
    public func mapNormalized(nx: Double, ny: Double, calibration: AffineCalibration = .identity) -> CGPoint {
        guard let target = targetDisplay else {
            return CGPoint(x: nx * 2560.0, y: ny * 1440.0)
        }
        return Self.mapNormalized(nx: nx, ny: ny, bounds: target.bounds, rotation: target.rotation, calibration: calibration)
    }

    /// Pure function for deterministic coordinate mapping and unit testing.
    public static func mapNormalized(
        nx: Double,
        ny: Double,
        bounds: CGRect,
        rotation: Double = 0,
        calibration: AffineCalibration = .identity
    ) -> CGPoint {
        // Apply display rotation first (raw sensor axes -> screen axes), unless calibration already encodes it.
        // When calibration is calibrated in screen space, apply rotation only if calibration is identity.
        let (ux, uy): (Double, Double)
        if calibration.isIdentity {
            let cx = min(1.0, max(0.0, nx))
            let cy = min(1.0, max(0.0, ny))
            let rot = Int(rotation.rounded()) % 360
            switch rot {
            case 90:
                ux = cy
                uy = 1.0 - cx
            case 180:
                ux = 1.0 - cx
                uy = 1.0 - cy
            case 270:
                ux = 1.0 - cy
                uy = cx
            default:
                ux = cx
                uy = cy
            }
        } else {
            (ux, uy) = calibration.apply(nx: nx, ny: ny)
        }

        // Clamp slightly inside display bounds so exact top/left bezel touches (y=0) hit the menu bar cleanly
        let rawX = bounds.origin.x + ux * bounds.size.width
        let rawY = bounds.origin.y + uy * bounds.size.height
        let clampedX = min(bounds.maxX - 1.0, max(bounds.origin.x + 1.0, rawX))
        let clampedY = min(bounds.maxY - 1.0, max(bounds.origin.y + 1.0, rawY))
        return CGPoint(x: clampedX, y: clampedY)
    }
}

private func displayReconfigCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo else { return }
    if flags.contains(.beginConfigurationFlag) { return }
    let mapper = Unmanaged<DisplayMapper>.fromOpaque(userInfo).takeUnretainedValue()
    DispatchQueue.main.async {
        mapper.refreshDisplays()
    }
}
