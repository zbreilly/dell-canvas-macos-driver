import Foundation
import CoreGraphics

/// Persists driver preferences via UserDefaults.
public final class DriverPreferences {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var penEnabled: Bool {
        get { defaults.object(forKey: "penEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "penEnabled") }
    }

    public var touchEnabled: Bool {
        get { defaults.object(forKey: "touchEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "touchEnabled") }
    }

    public var palmRejection: Bool {
        get { defaults.object(forKey: "palmRejection") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "palmRejection") }
    }

    public var naturalScrolling: Bool {
        get { defaults.object(forKey: "naturalScrolling") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "naturalScrolling") }
    }

    public var longPressRightClick: Bool {
        get { defaults.object(forKey: "longPressRightClick") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "longPressRightClick") }
    }

    public var threeFingerGestures: Bool {
        get { defaults.object(forKey: "threeFingerGestures") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "threeFingerGestures") }
    }

    public var barrel1Action: BarrelButtonAction {
        get {
            guard let raw = defaults.string(forKey: "barrel1Action"),
                  let val = BarrelButtonAction(rawValue: raw) else { return .rightClick }
            return val
        }
        set { defaults.set(newValue.rawValue, forKey: "barrel1Action") }
    }

    public var barrel2Action: BarrelButtonAction {
        get {
            guard let raw = defaults.string(forKey: "barrel2Action"),
                  let val = BarrelButtonAction(rawValue: raw) else { return .middleClick }
            return val
        }
        set { defaults.set(newValue.rawValue, forKey: "barrel2Action") }
    }

    public var totemMode: TotemDialMode {
        get {
            guard let raw = defaults.string(forKey: "totemMode"),
                  let val = TotemDialMode(rawValue: raw) else { return .scroll }
            return val
        }
        set { defaults.set(newValue.rawValue, forKey: "totemMode") }
    }

    public var pressureGamma: Double {
        get {
            let v = defaults.double(forKey: "pressureGamma")
            return v > 0 ? v : 1.0
        }
        set { defaults.set(newValue, forKey: "pressureGamma") }
    }

    public var preferredDisplayID: CGDirectDisplayID? {
        get {
            guard defaults.object(forKey: "preferredDisplayID") != nil else { return nil }
            let val = UInt32(defaults.integer(forKey: "preferredDisplayID"))
            return val > 0 ? val : nil
        }
        set {
            if let v = newValue {
                defaults.set(Int(v), forKey: "preferredDisplayID")
            } else {
                defaults.removeObject(forKey: "preferredDisplayID")
            }
        }
    }

    public var penCalibration: AffineCalibration {
        get {
            guard let data = defaults.data(forKey: "penCalibration"),
                  let cal = try? JSONDecoder().decode(AffineCalibration.self, from: data) else {
                return .identity
            }
            return cal
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: "penCalibration")
            }
        }
    }

    public var touchCalibration: AffineCalibration {
        get {
            guard let data = defaults.data(forKey: "touchCalibration"),
                  let cal = try? JSONDecoder().decode(AffineCalibration.self, from: data) else {
                return .identity
            }
            return cal
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: "touchCalibration")
            }
        }
    }

    public func apply(to mapper: DisplayMapper, pen: PenEngine, touch: TouchEngine) {
        mapper.preferredDisplayID = preferredDisplayID
        mapper.penCalibration = penCalibration
        mapper.touchCalibration = touchCalibration
        mapper.refreshDisplays()

        pen.enabled = penEnabled
        pen.barrel1Action = barrel1Action
        pen.barrel2Action = barrel2Action
        pen.pressureGamma = pressureGamma

        touch.enabled = touchEnabled
        touch.palmRejectionEnabled = palmRejection
        touch.naturalScrolling = naturalScrolling
        touch.longPressRightClick = longPressRightClick
        touch.threeFingerGestures = threeFingerGestures
        touch.totemMode = totemMode
    }
}
