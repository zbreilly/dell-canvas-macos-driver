import Foundation

/// USB hardware identifiers for Dell Canvas 27 (KV2718D).
public enum DellCanvasUSB {
    public static let wacomVendorID: Int = 0x056a
    public static let wacomISDV4ProductID: Int = 0x4200

    public static let coolTouchVendorID: Int = 0x2575
    public static let coolTouchProductID: Int = 0x0204
}

/// Parsed pen packet from Wacom ISD-V4 (0x056a:0x4200), supporting both Report ID 0x02 (standard) and 0x11 (high-res).
public struct PenReport: Equatable {
    public let reportID: UInt8
    public let tipSwitch: Bool
    public let barrelSwitch1: Bool
    public let eraser: Bool
    public let invert: Bool
    public let barrelSwitch2: Bool
    public let inRange: Bool

    /// Raw coordinates in device logical space.
    public let rawX: UInt16
    public let rawY: UInt16
    public let maxX: UInt16
    public let maxY: UInt16

    /// Normalized coordinates in [0.0, 1.0] (top-left origin).
    public var normalizedX: Double {
        maxX > 0 ? min(1.0, max(0.0, Double(rawX) / Double(maxX))) : 0.0
    }
    public var normalizedY: Double {
        maxY > 0 ? min(1.0, max(0.0, Double(rawY) / Double(maxY))) : 0.0
    }

    /// Raw tip pressure (0...4095) and normalized [0.0, 1.0].
    public let rawPressure: UInt16
    public var normalizedPressure: Double {
        min(1.0, max(0.0, Double(rawPressure) / 4095.0))
    }

    /// Hover distance (0...255).
    public let hoverDistance: UInt8

    /// Raw X/Y tilt in hundredths of a degree (-9000...9000 -> -90°...+90°).
    public let rawTiltX: Int16
    public let rawTiltY: Int16

    /// Normalized tilt in [-1.0, 1.0] for CoreGraphics kCGTabletEventTiltX / TiltY.
    /// Note: macOS CGEvent tilt uses +1.0 for right/down; clamp to [-1, 1].
    public var normalizedTiltX: Double {
        min(1.0, max(-1.0, Double(rawTiltX) / 9000.0))
    }
    public var normalizedTiltY: Double {
        min(1.0, max(-1.0, Double(rawTiltY) / 9000.0))
    }

    public var isTouchingGlass: Bool {
        tipSwitch || eraser
    }
}

/// Single finger contact from Advanced Silicon CoolTouch (0x2575:0x0204) Report ID 0x01.
public struct TouchContact: Equatable {
    public let id: UInt8
    public let tipSwitch: Bool
    public let rawX: UInt16
    public let rawY: UInt16

    public static let maxCoord: Double = 32767.0

    public var normalizedX: Double {
        min(1.0, max(0.0, Double(rawX) / Self.maxCoord))
    }
    public var normalizedY: Double {
        min(1.0, max(0.0, Double(rawY) / Self.maxCoord))
    }
}

/// Parsed multi-touch frame from CoolTouch (0x2575:0x0204) Report ID 0x01.
public struct TouchFrame: Equatable {
    public let contacts: [TouchContact]
    public let activeContacts: [TouchContact]
    public let scanTime: UInt16
    public let reportedCount: UInt8
}

/// Parsed Dell Canvas Totem (Surface Dial HID protocol) report from CoolTouch Report ID 0x05.
public struct TotemReport: Equatable {
    public let rawX: UInt16
    public let rawY: UInt16
    public let rotationDelta: Int16   // -360...360 degrees relative
    public let buttonPressed: Bool
    public let tipSwitch: Bool        // Totem resting on screen
    public let contactID: UInt8
    public let width: UInt16
    public let height: UInt16
    public let azimuth: UInt16        // 0...359 degrees
    public let scanTime: UInt16
    public let contactCount: UInt8

    public var normalizedX: Double {
        min(1.0, max(0.0, Double(rawX) / TouchContact.maxCoord))
    }
    public var normalizedY: Double {
        min(1.0, max(0.0, Double(rawY) / TouchContact.maxCoord))
    }
}

public enum HIDParsers {
    // Verified from live Dell Canvas 27 ISD-V4 HID Report Descriptor (373 bytes)
    public static let isdv4StandardMaxX: UInt16 = 29837  // 0x748d
    public static let isdv4StandardMaxY: UInt16 = 16783  // 0x418f
    public static let isdv4HighResMaxX: UInt16  = 59674  // 0xe91a
    public static let isdv4HighResMaxY: UInt16  = 33566  // 0x831e

    /// Parse a raw HID input report from Wacom ISD-V4 (0x056a:0x4200).
    /// Supports Report ID 0x02 (standard pen) and Report ID 0x11 (high-res vendor pen).
    /// Returns nil for Report ID 0x01 (legacy mouse) or malformed buffers.
    public static func parseWacomISDV4(_ bytes: UnsafeBufferPointer<UInt8>) -> PenReport? {
        guard bytes.count >= 13 else { return nil }
        let reportID = bytes[0]

        let maxX: UInt16
        let maxY: UInt16
        switch reportID {
        case 0x02:
            maxX = isdv4StandardMaxX
            maxY = isdv4StandardMaxY
        case 0x11:
            maxX = isdv4HighResMaxX
            maxY = isdv4HighResMaxY
        default:
            return nil
        }

        let flags = bytes[1]
        let tipSwitch     = (flags & 0x01) != 0
        let barrelSwitch1 = (flags & 0x02) != 0
        let eraser        = (flags & 0x04) != 0
        let invert        = (flags & 0x08) != 0
        let barrelSwitch2 = (flags & 0x10) != 0
        let inRange       = (flags & 0x20) != 0

        let rawX = readUInt16LE(bytes, offset: 2)
        let rawY = readUInt16LE(bytes, offset: 4)
        let rawPressure = readUInt16LE(bytes, offset: 6)
        let hoverDistance = bytes[8]
        let rawTiltX = Int16(bitPattern: readUInt16LE(bytes, offset: 9))
        let rawTiltY = Int16(bitPattern: readUInt16LE(bytes, offset: 11))

        return PenReport(
            reportID: reportID,
            tipSwitch: tipSwitch,
            barrelSwitch1: barrelSwitch1,
            eraser: eraser,
            invert: invert,
            barrelSwitch2: barrelSwitch2,
            inRange: inRange,
            rawX: rawX,
            rawY: rawY,
            maxX: maxX,
            maxY: maxY,
            rawPressure: rawPressure,
            hoverDistance: hoverDistance,
            rawTiltX: rawTiltX,
            rawTiltY: rawTiltY
        )
    }

    public static func parseWacomISDV4(_ array: [UInt8]) -> PenReport? {
        array.withUnsafeBufferPointer { parseWacomISDV4($0) }
    }

    /// Parse a raw HID input report from CoolTouch (0x2575:0x0204) Report ID 0x01 (54 bytes, 10 finger slots).
    public static func parseCoolTouch(_ bytes: UnsafeBufferPointer<UInt8>) -> TouchFrame? {
        guard bytes.count >= 54, bytes[0] == 0x01 else { return nil }

        let scanTime = readUInt16LE(bytes, offset: 51)
        let reportedCount = bytes[53]
        let slotLimit = min(10, Int(reportedCount))

        var allContacts: [TouchContact] = []
        var active: [TouchContact] = []
        allContacts.reserveCapacity(slotLimit)
        active.reserveCapacity(slotLimit)

        for i in 0..<slotLimit {
            let base = 1 + i * 5
            let header = bytes[base]
            let tip = (header & 0x01) != 0
            let id = (header >> 1) & 0x7f
            let x = readUInt16LE(bytes, offset: base + 1)
            let y = readUInt16LE(bytes, offset: base + 3)

            let contact = TouchContact(id: id, tipSwitch: tip, rawX: x, rawY: y)
            allContacts.append(contact)
            if tip {
                active.append(contact)
            }
        }

        // Some touch controllers occasionally emit active slots with reportedCount == 0 on continuation frames;
        // if reportedCount == 0, still treat as all-up unless a valid slot explicitly has tip == true and non-zero coords.
        if reportedCount == 0 {
            for i in 0..<10 {
                let base = 1 + i * 5
                let header = bytes[base]
                let tip = (header & 0x01) != 0
                if tip {
                    let id = (header >> 1) & 0x7f
                    let x = readUInt16LE(bytes, offset: base + 1)
                    let y = readUInt16LE(bytes, offset: base + 3)
                    let contact = TouchContact(id: id, tipSwitch: true, rawX: x, rawY: y)
                    allContacts.append(contact)
                    active.append(contact)
                }
            }
        }

        return TouchFrame(
            contacts: allContacts,
            activeContacts: active,
            scanTime: scanTime,
            reportedCount: reportedCount
        )
    }

    public static func parseCoolTouch(_ array: [UInt8]) -> TouchFrame? {
        array.withUnsafeBufferPointer { parseCoolTouch($0) }
    }

    /// Parse Dell Canvas Totem report from CoolTouch (0x2575:0x0204) Report ID 0x05 (21 bytes).
    public static func parseTotem(_ bytes: UnsafeBufferPointer<UInt8>) -> TotemReport? {
        guard bytes.count >= 21, bytes[0] == 0x05 else { return nil }

        let rawX = readUInt16LE(bytes, offset: 1)
        let rawY = readUInt16LE(bytes, offset: 3)
        // Bytes 5..8 are 32-bit vendor constant padding

        let rotBtn = readUInt16LE(bytes, offset: 9)
        // Bits 0..14 are signed 15-bit rotation (-360..360)
        var rawRot = Int16(bitPattern: rotBtn & 0x7fff)
        if (rawRot & 0x4000) != 0 {
            rawRot = Int16(bitPattern: UInt16(bitPattern: rawRot) | 0x8000)
        }
        let buttonPressed = (rotBtn & 0x8000) != 0

        let tipAndID = bytes[11]
        let tipSwitch = (tipAndID & 0x01) != 0
        let contactID = (tipAndID >> 1) & 0x7f

        let width = readUInt16LE(bytes, offset: 12)
        let height = readUInt16LE(bytes, offset: 14)
        let azimuth = readUInt16LE(bytes, offset: 16)
        let scanTime = readUInt16LE(bytes, offset: 18)
        let contactCount = bytes[20]

        return TotemReport(
            rawX: rawX,
            rawY: rawY,
            rotationDelta: rawRot,
            buttonPressed: buttonPressed,
            tipSwitch: tipSwitch,
            contactID: contactID,
            width: width,
            height: height,
            azimuth: azimuth,
            scanTime: scanTime,
            contactCount: contactCount
        )
    }

    public static func parseTotem(_ array: [UInt8]) -> TotemReport? {
        array.withUnsafeBufferPointer { parseTotem($0) }
    }

    @inline(__always)
    private static func readUInt16LE(_ bytes: UnsafeBufferPointer<UInt8>, offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }
}
