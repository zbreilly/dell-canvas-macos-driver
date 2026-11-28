import Foundation
import CoreGraphics

final class RecordingSink: EventSink {
    var events: [CGEvent] = []
    func post(_ event: CGEvent) {
        events.append(event)
    }
    func clear() { events.removeAll() }
}

var failures = 0
var passed = 0

func expect(_ condition: Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if condition {
        passed += 1
    } else {
        failures += 1
        fputs("FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)]: \(msg)\n", stderr)
    }
}

func expectClose(_ a: Double, _ b: Double, tol: Double = 0.001, _ msg: String, file: String = #file, line: Int = #line) {
    expect(abs(a - b) <= tol, "\(msg) (got \(a), expected \(b))", file: file, line: line)
}

@main
enum DriverTestsMain {
    static func main() {
        runAllTests()
    }
}

func runAllTests() {
// MARK: - 1. DisplayMapper Tests

do {
    let canvasBounds = CGRect(x: 3440, y: 412, width: 2560, height: 1440)
    let topLeft = DisplayMapper.mapNormalized(nx: 0, ny: 0, bounds: canvasBounds)
    let center = DisplayMapper.mapNormalized(nx: 0.5, ny: 0.5, bounds: canvasBounds)
    let botRight = DisplayMapper.mapNormalized(nx: 1.0, ny: 1.0, bounds: canvasBounds)

    expectClose(Double(topLeft.x), 3441.0, "Top-left X (1pt inset clamp)")
    expectClose(Double(topLeft.y), 413.0, "Top-left Y (1pt inset clamp for menu bar)")
    expectClose(Double(center.x), 4720.0, "Center X")
    expectClose(Double(center.y), 1132.0, "Center Y")
    expectClose(Double(botRight.x), 5999.0, "Bottom-right X (1pt inset clamp)")
    expectClose(Double(botRight.y), 1851.0, "Bottom-right Y (1pt inset clamp)")

    // 180-degree rotation
    let rot180 = DisplayMapper.mapNormalized(nx: 0.0, ny: 0.0, bounds: canvasBounds, rotation: 180)
    expectClose(Double(rot180.x), 5999.0, "Rotated 180 X")
    expectClose(Double(rot180.y), 1851.0, "Rotated 180 Y")

    // 5-point AffineCalibration solver (simulating offset + scale + slight skew)
    let targets: [CGPoint] = [
        CGPoint(x: 0.10, y: 0.10),
        CGPoint(x: 0.90, y: 0.10),
        CGPoint(x: 0.90, y: 0.90),
        CGPoint(x: 0.10, y: 0.90),
        CGPoint(x: 0.50, y: 0.50)
    ]
    // Simulate a sensor shifted by (-0.02, +0.015) and scaled by (0.96, 0.95)
    let samples = targets.map { t -> (raw: CGPoint, target: CGPoint) in
        let rx = (Double(t.x) - 0.02) / 0.96
        let ry = (Double(t.y) + 0.015) / 0.95
        return (raw: CGPoint(x: rx, y: ry), target: t)
    }
    let cal = AffineCalibration.fit(samples: samples)
    expect(cal != nil, "AffineCalibration fits 5-point samples")
    if let cal {
        expect(!cal.isIdentity, "Fitted calibration is non-identity")
        for s in samples {
            let (u, v) = cal.apply(nx: Double(s.raw.x), ny: Double(s.raw.y))
            expectClose(u, Double(s.target.x), tol: 1e-6, "Calibrated U matches target")
            expectClose(v, Double(s.target.y), tol: 1e-6, "Calibrated V matches target")
        }
    }

    // Collinear samples must safely return nil
    let bad = AffineCalibration.fit(samples: [
        (CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.1, y: 0.1)),
        (CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.5, y: 0.5)),
        (CGPoint(x: 0.9, y: 0.9), CGPoint(x: 0.9, y: 0.9))
    ])
    expect(bad == nil, "Collinear calibration points rejected")
}

// MARK: - 2. Wacom ISD-V4 Parser Tests

do {
    // Report ID 0x02: standard pen, tip+inRange+barrel1, mid X/Y, half pressure, tilt (-4500, +3000)
    let xVal: UInt16 = 14918
    let yVal: UInt16 = 8391
    let pVal: UInt16 = 2048
    let tx: UInt16 = UInt16(bitPattern: Int16(-4500))
    let ty: UInt16 = UInt16(bitPattern: Int16(3000))
    let pkt: [UInt8] = [
        0x02,
        0x23, // bit0 tip + bit1 barrel1 + bit5 inRange
        UInt8(xVal & 0xff), UInt8(xVal >> 8),
        UInt8(yVal & 0xff), UInt8(yVal >> 8),
        UInt8(pVal & 0xff), UInt8(pVal >> 8),
        12,   // hover
        UInt8(tx & 0xff), UInt8(tx >> 8),
        UInt8(ty & 0xff), UInt8(ty >> 8)
    ]

    let rep = HIDParsers.parseWacomISDV4(pkt)
    expect(rep != nil, "ISD-V4 Report 0x02 parsed")
    if let rep {
        expect(rep.inRange && rep.tipSwitch && rep.barrelSwitch1, "ISD-V4 flags parsed")
        expect(!rep.eraser && !rep.invert && !rep.barrelSwitch2, "ISD-V4 cleared flags")
        expectClose(rep.normalizedX, 0.5, tol: 0.001, "ISD-V4 0x02 normalized X")
        expectClose(rep.normalizedY, 0.5, tol: 0.001, "ISD-V4 0x02 normalized Y")
        expectClose(rep.normalizedPressure, 2048.0 / 4095.0, tol: 0.001, "ISD-V4 pressure")
        expectClose(rep.normalizedTiltX, -0.5, tol: 0.001, "ISD-V4 negative tiltX")
        expectClose(rep.normalizedTiltY, 1.0 / 3.0, tol: 0.001, "ISD-V4 positive tiltY")
    }

    // Report ID 0x11: high-res mode (2x X/Y range)
    var hiPkt = pkt
    hiPkt[0] = 0x11
    let hx: UInt16 = 59674
    let hy: UInt16 = 33566
    hiPkt[2] = UInt8(hx & 0xff); hiPkt[3] = UInt8(hx >> 8)
    hiPkt[4] = UInt8(hy & 0xff); hiPkt[5] = UInt8(hy >> 8)
    let hiRep = HIDParsers.parseWacomISDV4(hiPkt)
    expect(hiRep != nil, "ISD-V4 Report 0x11 parsed")
    if let hiRep {
        expectClose(hiRep.normalizedX, 1.0, tol: 0.0001, "ISD-V4 0x11 max X")
        expectClose(hiRep.normalizedY, 1.0, tol: 0.0001, "ISD-V4 0x11 max Y")
    }

    // Report ID 0x01 (legacy relative mouse) should return nil
    var mousePkt = pkt
    mousePkt[0] = 0x01
    expect(HIDParsers.parseWacomISDV4(mousePkt) == nil, "Legacy mouse report 0x01 ignored")
}

// MARK: - 3. CoolTouch & Totem Parser Tests

do {
    var pkt = [UInt8](repeating: 0, count: 54)
    pkt[0] = 0x01
    // Contact 0: id=3, tip=1, (16384, 16384)
    pkt[1] = (3 << 1) | 1
    pkt[2] = 0x00; pkt[3] = 0x40
    pkt[4] = 0x00; pkt[5] = 0x40
    // Contact 1: id=7, tip=1, (32767, 0)
    pkt[6] = (7 << 1) | 1
    pkt[7] = 0xff; pkt[8] = 0x7f
    pkt[9] = 0x00; pkt[10] = 0x00
    // Contact 2: id=9, tip=0 (lifted)
    pkt[11] = (9 << 1) | 0
    pkt[51] = 0x34; pkt[52] = 0x12 // scanTime
    pkt[53] = 3 // reportedCount

    let frame = HIDParsers.parseCoolTouch(pkt)
    expect(frame != nil, "CoolTouch Report 0x01 parsed")
    if let frame {
        expect(frame.contacts.count == 3, "3 reported contacts")
        expect(frame.activeContacts.count == 2, "2 active contacts")
        expect(frame.activeContacts[0].id == 3, "Contact 0 ID")
        expectClose(frame.activeContacts[0].normalizedX, 16384.0 / 32767.0, tol: 0.001, "Contact 0 X")
        expect(frame.activeContacts[1].id == 7, "Contact 1 ID")
        expectClose(frame.activeContacts[1].normalizedX, 1.0, tol: 0.001, "Contact 1 X")
        expect(frame.scanTime == 0x1234, "ScanTime parsed")
    }

    // Totem Report ID 0x05 with negative 15-bit rotation (-15) and button pressed
    var tpkt = [UInt8](repeating: 0, count: 21)
    tpkt[0] = 0x05
    tpkt[1] = 0x00; tpkt[2] = 0x40 // x=16384
    tpkt[3] = 0x00; tpkt[4] = 0x40 // y=16384
    let neg15 = UInt16(bitPattern: Int16(-15)) & 0x7fff
    let rotBtn = neg15 | 0x8000 // button pressed
    tpkt[9] = UInt8(rotBtn & 0xff)
    tpkt[10] = UInt8(rotBtn >> 8)
    tpkt[11] = (2 << 1) | 1 // id=2, tip=1
    tpkt[16] = 90; tpkt[17] = 0 // azimuth = 90
    tpkt[20] = 1

    let totem = HIDParsers.parseTotem(tpkt)
    expect(totem != nil, "Totem Report 0x05 parsed")
    if let totem {
        expect(totem.rotationDelta == -15, "Totem signed 15-bit negative rotation (-15)")
        expect(totem.buttonPressed, "Totem button bit")
        expect(totem.tipSwitch && totem.contactID == 2, "Totem tip & contactID")
        expect(totem.azimuth == 90, "Totem azimuth")
    }
}

// MARK: - 4. PenEngine & TouchEngine Integration + Palm Rejection Tests

do {
    let mapper = DisplayMapper()
    let sink = RecordingSink()
    let pen = PenEngine(mapper: mapper, sink: sink)
    let touch = TouchEngine(mapper: mapper, penEngine: pen, sink: sink)
    touch.tapReleaseDelay = 0 // synchronous release for unit tests

    func makePen(inRange: Bool, tip: Bool = false, invert: Bool = false, eraser: Bool = false, p: UInt16 = 0) -> PenReport {
        PenReport(
            reportID: 0x11,
            tipSwitch: tip,
            barrelSwitch1: false,
            eraser: eraser,
            invert: invert,
            barrelSwitch2: false,
            inRange: inRange,
            rawX: 29837,
            rawY: 16783,
            maxX: 59674,
            maxY: 33566,
            rawPressure: p,
            hoverDistance: 5,
            rawTiltX: 1800,
            rawTiltY: -900
        )
    }

    // Hover -> Tip Down -> Drag -> Tip Up -> Flip to Eraser -> Leave
    pen.process(makePen(inRange: true, tip: false), now: 10.0)
    expect(sink.events.count == 2, "Proximity enter + hover move emitted")
    expect(sink.events[0].type == .tabletProximity, "First event is tabletProximity")
    expect(sink.events[0].getIntegerValueField(.tabletProximityEventEnterProximity) == 1, "Enter proximity=1")
    expect(sink.events[0].getIntegerValueField(.tabletProximityEventPointerType) == 1, "PointerType=Pen(1)")
    expect(sink.events[1].type == .mouseMoved, "Second event is hover mouseMoved")

    // While pen is in proximity, touch MUST be rejected (palm rejection)
    sink.clear()
    let touchDownFrame = TouchFrame(
        contacts: [TouchContact(id: 1, tipSwitch: true, rawX: 16384, rawY: 16384)],
        activeContacts: [TouchContact(id: 1, tipSwitch: true, rawX: 16384, rawY: 16384)],
        scanTime: 1,
        reportedCount: 1
    )
    touch.process(touchDownFrame, now: 10.05)
    expect(sink.events.isEmpty, "Touch rejected while pen is in proximity")

    // Pen tip down with pressure
    pen.process(makePen(inRange: true, tip: true, p: 2048), now: 10.1)
    expect(sink.events.count == 1 && sink.events[0].type == .leftMouseDown, "Pen tip down emits leftMouseDown")
    expect(sink.events[0].getIntegerValueField(.mouseEventSubtype) == Int64(CGEventMouseSubtype.tabletPoint.rawValue), "Subtype is tabletPoint")
    expectClose(sink.events[0].getDoubleValueField(.tabletEventPointPressure), 2048.0 / 4095.0, tol: 0.01, "Pressure propagated to CGEvent")
    expectClose(sink.events[0].getDoubleValueField(.tabletEventTiltX), 0.2, tol: 0.01, "TiltX propagated")

    // Flip to eraser
    sink.clear()
    pen.process(makePen(inRange: true, tip: false, invert: true, eraser: false), now: 10.2)
    expect(sink.events.contains { $0.type == .tabletProximity && $0.getIntegerValueField(.tabletProximityEventPointerType) == 3 }, "Eraser proximity pointerType=3 emitted")

    // Leave proximity
    sink.clear()
    pen.process(makePen(inRange: false), now: 10.3)
    expect(!pen.isInProximity, "Pen exited proximity")

    // Touch within palm rejection cooldown (0.40s) is still ignored
    sink.clear()
    touch.process(touchDownFrame, now: 10.5)
    expect(sink.events.isEmpty, "Touch rejected during palm-rejection cooldown")

    // Touch after cooldown works: tap -> left click with matching eventNumber
    sink.clear()
    touch.process(touchDownFrame, now: 11.0)
    let touchUpFrame = TouchFrame(contacts: [], activeContacts: [], scanTime: 2, reportedCount: 0)
    touch.process(touchUpFrame, now: 11.1)
    let downEv = sink.events.first { $0.type == .leftMouseDown }
    let upEv = sink.events.first { $0.type == .leftMouseUp }
    expect(downEv != nil && upEv != nil, "1-finger tap emits leftMouseDown and leftMouseUp")
    if let downEv, let upEv {
        let n1 = downEv.getIntegerValueField(.mouseEventNumber)
        let n2 = upEv.getIntegerValueField(.mouseEventNumber)
        expect(n1 > 0 && n1 == n2, "Tap down/up share non-zero mouseEventNumber")
    }

    // Menu bar zone touch (ny ~ 0.005 -> top 7px of display) immediately emits leftMouseDown on touchdown
    sink.clear()
    let menuBarTouch = TouchFrame(
        contacts: [TouchContact(id: 1, tipSwitch: true, rawX: 5000, rawY: 160)],
        activeContacts: [TouchContact(id: 1, tipSwitch: true, rawX: 5000, rawY: 160)],
        scanTime: 5,
        reportedCount: 1
    )
    touch.process(menuBarTouch, now: 11.5)
    expect(sink.events.contains { $0.type == .leftMouseDown }, "Menu bar zone touch immediately emits leftMouseDown on touchdown")
    touch.process(touchUpFrame, now: 11.6)
    expect(sink.events.contains { $0.type == .leftMouseUp }, "Menu bar zone lift emits leftMouseUp")

    // 2-finger smooth scroll
    sink.clear()
    let twoStart = TouchFrame(
        contacts: [],
        activeContacts: [
            TouchContact(id: 1, tipSwitch: true, rawX: 10000, rawY: 10000),
            TouchContact(id: 2, tipSwitch: true, rawX: 15000, rawY: 10000)
        ],
        scanTime: 3,
        reportedCount: 2
    )
    let twoMove = TouchFrame(
        contacts: [],
        activeContacts: [
            TouchContact(id: 1, tipSwitch: true, rawX: 10000, rawY: 13000),
            TouchContact(id: 2, tipSwitch: true, rawX: 15000, rawY: 13000)
        ],
        scanTime: 4,
        reportedCount: 2
    )
    touch.process(twoStart, now: 12.0)
    touch.process(twoMove, now: 12.05)
    expect(sink.events.contains { $0.type == .scrollWheel }, "2-finger pan emits scrollWheel")
    touch.process(touchUpFrame, now: 12.1)
}

if failures > 0 {
    fputs("FAILED: \(failures) test(s) failed, \(passed) passed.\n", stderr)
    exit(1)
} else {
    print("ALL TESTS PASSED (\(passed) assertions).")
}
}
