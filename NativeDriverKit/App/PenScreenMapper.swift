import Foundation
import CoreGraphics
import ApplicationServices
import AppKit

/// Remaps native DriverKit stylus events (`kCGEventMouseSubtypeTabletPoint`) from macOS's
/// default Main Display coordinate space onto the selected Dell Canvas display (`Dell KV2718D`).
/// Leaves regular mice, trackpads, and native macOS 27 touch events completely untouched.
final class PenScreenMapper {
    var enabled: Bool = true
    var targetBounds: CGRect = .zero
    var sourceBounds: CGRect = .zero
    var onStatusChanged: ((Bool, String) -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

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
            (1 << CGEventType.tabletPointer.rawValue)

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

        // Only remap stylus/tablet events (leave mice, trackpads, and touch untouched)
        let isTabletEvent = (type == .tabletPointer) ||
            (event.getIntegerValueField(.mouseEventSubtype) == Int64(CGEventMouseSubtype.tabletPoint.rawValue))
        guard isTabletEvent else {
            return Unmanaged.passUnretained(event)
        }

        let loc = event.location
        let nx = min(1.0, max(0.0, (loc.x - sourceBounds.origin.x) / sourceBounds.width))
        let ny = min(1.0, max(0.0, (loc.y - sourceBounds.origin.y) / sourceBounds.height))

        let mappedX = targetBounds.origin.x + nx * targetBounds.width
        let mappedY = targetBounds.origin.y + ny * targetBounds.height
        event.location = CGPoint(x: mappedX, y: mappedY)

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
