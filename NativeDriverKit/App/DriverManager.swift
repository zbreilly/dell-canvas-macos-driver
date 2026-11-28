import Foundation
import SwiftUI
import AppKit
import CoreGraphics
import IOKit
import SystemExtensions

struct CanvasDisplay: Identifiable, Hashable {
    let id: CGDirectDisplayID
    let name: String
    let uuid: String
    let vendorID: UInt32
    let modelID: UInt32
    let bounds: CGRect
    let touchCapabilities: UInt

    var isDellCanvas: Bool {
        if vendorID == 0x10ac && modelID == 0x410c { return true }
        let lower = name.lowercased()
        return lower.contains("kv2718") || lower.contains("canvas")
    }
}

struct DriverServiceStatus {
    var connected: Bool = false
    var highResActive: Bool = false
    var packetCount: UInt64 = 0
    var boundDisplayUUID: String = ""
}

@MainActor
final class DriverManager: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    static let dextBundleIdentifier = "io.github.zbreilly.canvas27.dext"

    @Published var extensionStatus: String = "Ready to install"
    @Published var extensionBusy: Bool = false
    @Published var lastError: String?

    @Published var displays: [CanvasDisplay] = []
    @Published var selectedDisplayID: CGDirectDisplayID = 0

    @Published var touchStatus = DriverServiceStatus()
    @Published var penStatus = DriverServiceStatus()

    @Published var penRemapEnabled: Bool = true {
        didSet {
            penMapper.enabled = penRemapEnabled
            if penRemapEnabled {
                _ = penMapper.start(promptForAccessibility: false)
            } else {
                penMapper.stop()
            }
        }
    }
    @Published var penRemapActive: Bool = false
    @Published var penRemapStatus: String = "Checking Accessibility permission…"
    @Published var penTelemetry: String = "No pen events yet"
    @Published var stylusCalibration: StylusAffineCalibration = StylusAffineCalibration.load()
    @Published var calibrationSummary: String = ""

    private let penMapper = PenScreenMapper()
    private var activeCalibrationWindow: StylusCalibrationWindowController?
    private var pollTimer: Timer?
    private var reconfigRegistered = false

    override init() {
        super.init()
        penMapper.calibration = stylusCalibration
        calibrationSummary = stylusCalibration.isIdentity ? "Default (uncalibrated)" : "5-Point Calibrated ✓"
        penMapper.onStatusChanged = { [weak self] active, msg in
            Task { @MainActor in
                self?.penRemapActive = active
                self?.penRemapStatus = msg
            }
        }
        penMapper.onTelemetry = { [weak self] info in
            Task { @MainActor in
                self?.penTelemetry = info
            }
        }
        refreshDisplays()
        registerDisplayCallback()
        _ = penMapper.start(promptForAccessibility: true)
        startPollingDriverStatus()
    }

    deinit {
        penMapper.stop()
        pollTimer?.invalidate()
        if reconfigRegistered {
            let ptr = Unmanaged.passUnretained(self).toOpaque()
            CGDisplayRemoveReconfigurationCallback(nativeDisplayReconfigCallback, ptr)
        }
    }

    var selectedDisplay: CanvasDisplay? {
        displays.first(where: { $0.id == selectedDisplayID }) ?? displays.first(where: { $0.isDellCanvas }) ?? displays.first
    }

    // MARK: - SystemExtension Lifecycle

    func activateDriver() {
        lastError = nil
        extensionBusy = true
        extensionStatus = "Submitting DriverKit activation request…"
        let req = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.dextBundleIdentifier,
            queue: .main
        )
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    func deactivateDriver() {
        lastError = nil
        extensionBusy = true
        extensionStatus = "Submitting DriverKit deactivation request…"
        let req = OSSystemExtensionRequest.deactivationRequest(
            forExtensionWithIdentifier: Self.dextBundleIdentifier,
            queue: .main
        )
        req.delegate = self
        OSSystemExtensionManager.shared.submitRequest(req)
    }

    nonisolated func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        return .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        Task { @MainActor in
            self.extensionStatus = "Approval required in System Settings → General → Login Items & Extensions → Driver Extensions"
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        Task { @MainActor in
            self.extensionBusy = false
            switch result {
            case .completed:
                self.extensionStatus = "DriverKit extension active!"
                self.syncDisplayUUIDToDrivers()
                self.refreshDriverStatus()
            case .willCompleteAfterReboot:
                self.extensionStatus = "DriverKit extension installed — reboot required to complete."
            @unknown default:
                self.extensionStatus = "Completed (status \(result.rawValue))"
            }
        }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        Task { @MainActor in
            self.extensionBusy = false
            self.lastError = error.localizedDescription
            self.extensionStatus = "Failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Display Discovery & UUID Sync

    func refreshDisplays() {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        guard count > 0 else {
            displays = []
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

        var list: [CanvasDisplay] = []
        for id in ids {
            let bounds = CGDisplayBounds(id)
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            var uuidStr = ""
            if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
                uuidStr = (CFUUIDCreateString(nil, uuid) as String?) ?? ""
            }
            let screen = screensByID[id]
            let name = screen?.localizedName ?? String(format: "Display 0x%04x:0x%04x", vendor, model)
            var touchCaps: UInt = 0
            if #available(macOS 27.0, *), let screen {
                touchCaps = screen.touchCapabilities.rawValue
            }
            list.append(CanvasDisplay(
                id: id,
                name: name,
                uuid: uuidStr,
                vendorID: vendor,
                modelID: model,
                bounds: bounds,
                touchCapabilities: touchCaps
            ))
        }

        displays = list
        if selectedDisplayID == 0 || !list.contains(where: { $0.id == selectedDisplayID }) {
            selectedDisplayID = (list.first(where: { $0.isDellCanvas }) ?? list.first)?.id ?? 0
        }
        updatePenMapperBounds()
        syncDisplayUUIDToDrivers()
    }

    func updatePenMapperBounds() {
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let targetBounds = selectedDisplay?.bounds ?? mainBounds
        penMapper.updateBounds(source: mainBounds, target: targetBounds)
    }

    func requestAccessibilityForPenMap() {
        _ = penMapper.start(promptForAccessibility: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func startStylusCalibration() {
        guard penMapper.start(promptForAccessibility: true) else { return }
        activeCalibrationWindow?.cancel()

        let targetID = selectedDisplay?.id ?? CGMainDisplayID()
        let targetScreen = NSScreen.screens.first { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return false }
            return CGDirectDisplayID(num.uint32Value) == targetID
        } ?? NSScreen.main

        guard let targetScreen else { return }

        let ctrl = StylusCalibrationWindowController(
            screen: targetScreen,
            onComplete: { [weak self] cal, maxErrPx in
                Task { @MainActor in
                    guard let self else { return }
                    self.penMapper.calibrationHandler = nil
                    self.stylusCalibration = cal
                    self.penMapper.calibration = cal
                    cal.save()
                    self.calibrationSummary = String(format: "5-Point Calibrated ✓ (%.1f px fit)", maxErrPx)
                    self.activeCalibrationWindow = nil
                }
            },
            onCancel: { [weak self] in
                Task { @MainActor in
                    self?.penMapper.calibrationHandler = nil
                    self?.activeCalibrationWindow = nil
                }
            }
        )

        activeCalibrationWindow = ctrl
        penMapper.calibrationHandler = { [weak ctrl] nx, ny, pressed, pressure in
            ctrl?.handleRawStylusSample(nx: nx, ny: ny, pressed: pressed, pressure: pressure)
        }
        ctrl.show()
    }

    func resetStylusCalibration() {
        stylusCalibration = .identity
        penMapper.calibration = .identity
        stylusCalibration.save()
        calibrationSummary = "Default (uncalibrated)"
    }

    private func registerDisplayCallback() {
        let ptr = Unmanaged.passUnretained(self).toOpaque()
        if CGDisplayRegisterReconfigurationCallback(nativeDisplayReconfigCallback, ptr) == .success {
            reconfigRegistered = true
        }
    }

    // MARK: - IOUserClient IPC to DellCanvasHIDDriver.dext

    func syncDisplayUUIDToDrivers() {
        guard let target = selectedDisplay, !target.uuid.isEmpty else { return }
        var payload = DellCanvasDisplayUUIDPayload()
        _ = target.uuid.withCString { cstr in
            withUnsafeMutableBytes(of: &payload.uuid) { raw in
                strlcpy(raw.baseAddress!.assumingMemoryBound(to: CChar.self), cstr, raw.count)
            }
        }
        _ = sendStruct(serviceName: "DellCanvasTouchDriver", selector: UInt32(kDellCanvasSelectorSetDisplayUUID), input: payload)
        _ = sendStruct(serviceName: "DellCanvasPenDriver", selector: UInt32(kDellCanvasSelectorSetDisplayUUID), input: payload)
        refreshDriverStatus()
    }

    func sendCalibration(to serviceName: String, a: Double, b: Double, c: Double, d: Double, e: Double, f: Double) -> Bool {
        let payload = DellCanvasCalibrationPayload(a: a, b: b, c: c, d: d, e: e, f: f)
        return sendStruct(serviceName: serviceName, selector: UInt32(kDellCanvasSelectorSetCalibration), input: payload)
    }

    func resetCalibration(for serviceName: String) {
        _ = sendCalibration(to: serviceName, a: 1, b: 0, c: 0, d: 0, e: 1, f: 0)
    }

    func refreshDriverStatus() {
        touchStatus = queryStatus(serviceName: "DellCanvasTouchDriver")
        penStatus = queryStatus(serviceName: "DellCanvasPenDriver")
    }

    private func startPollingDriverStatus() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refreshDriverStatus()
                if self.penRemapEnabled && !self.penRemapActive && AXIsProcessTrusted() {
                    _ = self.penMapper.start(promptForAccessibility: false)
                }
            }
        }
    }

    private func openConnection(serviceName: String) -> io_connect_t? {
        guard let matching = IOServiceNameMatching(serviceName) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }

        var connect: io_connect_t = IO_OBJECT_NULL
        let kr = IOServiceOpen(service, mach_task_self_, 0, &connect)
        guard kr == KERN_SUCCESS, connect != IO_OBJECT_NULL else { return nil }
        return connect
    }

    private func sendStruct<T>(serviceName: String, selector: UInt32, input: T) -> Bool {
        guard let connect = openConnection(serviceName: serviceName) else { return false }
        defer { IOServiceClose(connect) }

        var mutableInput = input
        let kr = withUnsafeBytes(of: &mutableInput) { raw -> kern_return_t in
            IOConnectCallStructMethod(connect, selector, raw.baseAddress, raw.count, nil, nil)
        }
        return kr == KERN_SUCCESS
    }

    private func queryStatus(serviceName: String) -> DriverServiceStatus {
        guard let connect = openConnection(serviceName: serviceName) else {
            return DriverServiceStatus(connected: false)
        }
        defer { IOServiceClose(connect) }

        var out = DellCanvasStatusPayload()
        var outSize = MemoryLayout<DellCanvasStatusPayload>.size
        let kr = withUnsafeMutableBytes(of: &out) { raw -> kern_return_t in
            IOConnectCallStructMethod(connect, UInt32(kDellCanvasSelectorGetStatus), nil, 0, raw.baseAddress, &outSize)
        }
        guard kr == KERN_SUCCESS else {
            return DriverServiceStatus(connected: true)
        }

        let uuid = withUnsafeBytes(of: &out.displayUUID) { raw -> String in
            let ptr = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
            return String(cString: ptr)
        }
        return DriverServiceStatus(
            connected: true,
            highResActive: out.highResActive != 0,
            packetCount: out.packetCount,
            boundDisplayUUID: uuid
        )
    }

    func openDriverExtensionsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences") {
            NSWorkspace.shared.open(url)
        }
    }
}

private func nativeDisplayReconfigCallback(
    _ display: CGDirectDisplayID,
    _ flags: CGDisplayChangeSummaryFlags,
    _ userInfo: UnsafeMutableRawPointer?
) {
    guard let userInfo, !flags.contains(.beginConfigurationFlag) else { return }
    let mgr = Unmanaged<DriverManager>.fromOpaque(userInfo).takeUnretainedValue()
    Task { @MainActor in
        mgr.refreshDisplays()
    }
}
