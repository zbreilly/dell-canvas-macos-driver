import SwiftUI
import AppKit

@main
struct DellCanvasApp: App {
    @StateObject private var manager = DriverManager()

    var body: some Scene {
        WindowGroup("Dell Canvas 27 — Native DriverKit") {
            ContentView(manager: manager)
                .frame(minWidth: 580, minHeight: 500)
        }
        .windowResizability(.contentSize)
    }
}

struct ContentView: View {
    @ObservedObject var manager: DriverManager

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            headerSection
            Divider()
            extensionControlSection
            Divider()
            displayBindingSection
            Divider()
            hardwareStatusSection
            Spacer()
        }
        .padding(24)
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.draw.fill")
                .font(.system(size: 32))
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Dell Canvas 27 Native Driver (HIDDriverKit)")
                    .font(.title2.bold())
                Text("Binds CoolTouch (2575:0204) & Wacom ISD-V4 (056a:4200) directly into macOS 27 IOHIDFamily")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var extensionControlSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("DriverKit System Extension")
                .font(.headline)

            HStack(spacing: 12) {
                Button("Install / Update Driver") {
                    manager.activateDriver()
                }
                .buttonStyle(.borderedProminent)
                .disabled(manager.extensionBusy)

                Button("Uninstall Driver") {
                    manager.deactivateDriver()
                }
                .disabled(manager.extensionBusy)

                Button("Open Driver Extensions Settings") {
                    manager.openDriverExtensionsSettings()
                }
            }

            HStack(spacing: 8) {
                if manager.extensionBusy {
                    ProgressView().controlSize(.small)
                }
                Text(manager.extensionStatus)
                    .font(.callout)
                    .foregroundStyle(manager.lastError == nil ? Color.secondary : Color.red)
                    .textSelection(.enabled)
            }
        }
    }

    private var displayBindingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Target Display (displayUUID Binding)")
                    .font(.headline)
                Spacer()
                Button("Refresh Displays") {
                    manager.refreshDisplays()
                }
                .controlSize(.small)
            }

            Picker("Dell Canvas Monitor", selection: $manager.selectedDisplayID) {
                ForEach(manager.displays) { d in
                    Text("\(d.name) — \(Int(d.bounds.width))×\(Int(d.bounds.height))\(d.isDellCanvas ? " (Dell Canvas)" : "")")
                        .tag(d.id)
                }
            }
            .onChange(of: manager.selectedDisplayID) {
                manager.updatePenMapperBounds()
                manager.syncDisplayUUIDToDrivers()
            }

            Toggle("Map Pen (Wacom ISD-V4) to Selected Monitor", isOn: $manager.penRemapEnabled)
            HStack(spacing: 8) {
                Circle()
                    .fill(manager.penRemapActive ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(manager.penRemapStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if !manager.penRemapActive && manager.penRemapEnabled {
                    Button("Grant Accessibility…") {
                        manager.requestAccessibilityForPenMap()
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: 10) {
                Button("Calibrate Stylus (5-Point)…") {
                    manager.startStylusCalibration()
                }
                .disabled(!manager.penRemapActive)

                Button("Reset Calibration") {
                    manager.resetStylusCalibration()
                }
                .disabled(manager.stylusCalibration.isIdentity)

                Text(manager.calibrationSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text("Live Pen Telemetry: \(manager.penTelemetry)")
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            if let target = manager.selectedDisplay {
                HStack {
                    Text("displayUUID:")
                        .font(.caption.bold())
                    Text(target.uuid)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Text("touchCapabilities: \(target.touchCapabilities)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button("Push displayUUID to Active Drivers") {
                manager.syncDisplayUUIDToDrivers()
            }
            .controlSize(.small)
        }
    }

    private var hardwareStatusSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Live DriverKit Services")
                .font(.headline)

            statusCard(
                title: "CoolTouch Multi-Touch (2575:0204)",
                status: manager.touchStatus,
                extra: nil,
                onResetCal: { manager.resetCalibration(for: "DellCanvasTouchDriver") }
            )

            statusCard(
                title: "Wacom ISD-V4 Pen (056a:4200)",
                status: manager.penStatus,
                extra: manager.penStatus.highResActive ? "High-Res (0x11)" : "Standard (0x02)",
                onResetCal: { manager.resetCalibration(for: "DellCanvasPenDriver") }
            )
        }
    }

    private func statusCard(
        title: String,
        status: DriverServiceStatus,
        extra: String?,
        onResetCal: @escaping () -> Void
    ) -> some View {
        HStack {
            Circle()
                .fill(status.connected ? Color.green : Color.orange)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.bold())
                if status.connected {
                    let modeSuffix = extra.map { " · \($0)" } ?? ""
                    Text("Matched · \(status.packetCount) packets\(modeSuffix) · UUID: \(status.boundDisplayUUID)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Waiting for DriverKit match (install & approve extension, then replug USB if needed)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if status.connected {
                Button("Reset Cal", action: onResetCal)
                    .controlSize(.small)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
