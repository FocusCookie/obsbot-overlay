import Foundation
import IOKit
import CUSB

public struct USBError: Error, CustomStringConvertible {
    public let code: Int32
    public let what: String
    public var description: String { String(format: "%@ failed (0x%08x)", what, UInt32(bitPattern: code)) }
}

/// One attached Tiny SE. Not thread-safe: use it from one serial queue.
public final class ObsbotDevice {
    private let handle: OpaquePointer
    public let registryID: UInt64
    private var seq: UInt16 = UInt16.random(in: 1...0x7FFF)

    public init(service: io_service_t) throws {
        var err: Int32 = 0
        guard let h = cusb_create(service, &err) else { throw USBError(code: err, what: "open USB device") }
        handle = h
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &id)
        registryID = id
    }

    deinit { cusb_destroy(handle) }

    /// First matching camera currently in the registry (for the CLI).
    public static func findFirst() throws -> ObsbotDevice {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, matchingDictionary())
        guard svc != 0 else { throw USBError(code: -1, what: "find OBSBOT 3564:FEFF") }
        defer { IOObjectRelease(svc) }
        return try ObsbotDevice(service: svc)
    }

    public static func matchingDictionary() -> CFMutableDictionary {
        let d = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
        d["idVendor"] = Obsbot.vendorID
        d["idProduct"] = Obsbot.productID
        return d as CFMutableDictionary
    }

    // MARK: raw UVC

    private func uvc(_ req: Obsbot.Request, unit: UInt8, selector: UInt8, _ buf: inout [UInt8]) throws {
        let isGet = req.rawValue & 0x80 != 0
        var done: UInt32 = 0
        let kr = buf.withUnsafeMutableBytes { p in
            cusb_control(handle, isGet ? 0xA1 : 0x21, req.rawValue, UInt16(selector) << 8,
                         UInt16(unit) << 8 | Obsbot.videoControlInterface,
                         p.baseAddress, UInt16(p.count), 1000, &done)
        }
        if kr != 0 { throw USBError(code: kr, what: "UVC 0x\(String(req.rawValue, radix: 16)) unit \(unit) sel \(selector)") }
        if isGet && Int(done) < buf.count { buf = Array(buf.prefix(Int(done))) }
    }

    public func get(unit: UInt8, selector: UInt8, length: Int, request: Obsbot.Request = .getCur) throws -> [UInt8] {
        var b = [UInt8](repeating: 0, count: length)
        try uvc(request, unit: unit, selector: selector, &b)
        return b
    }

    /// When true, every SET is written to the log (defaults write local.obsbot-overlay traceUSB -bool true).
    nonisolated(unsafe) public static var traceSets = UserDefaults.standard.bool(forKey: "traceUSB")

    public func set(unit: UInt8, selector: UInt8, _ data: [UInt8]) throws {
        if Self.traceSets {
            let n = unit == Obsbot.extensionUnit && selector == Obsbot.XU.vendorFrame.rawValue ? 28 : 8
            Log.write("USB SET unit \(unit) sel 0x\(String(selector, radix: 16)): " + data.prefix(n).map { String(format: "%02x", $0) }.joined(separator: " "))
        }
        var b = data
        try uvc(.setCur, unit: unit, selector: selector, &b)
    }

    // MARK: typed operations

    public func status() throws -> Obsbot.Status {
        let b = try get(unit: Obsbot.extensionUnit, selector: Obsbot.XU.aiMode.rawValue, length: Obsbot.xuLength)
        guard let s = Obsbot.Status(b) else { throw USBError(code: -4, what: "short status block") }
        return s
    }

    public func zoom() throws -> Int {
        let b = try get(unit: Obsbot.cameraTerminal, selector: Obsbot.CT.zoomAbsolute.rawValue, length: 2)
        return Int(Int16(bitPattern: UInt16(b[0]) | UInt16(b[1]) << 8))
    }

    public func setZoom(_ units: Int) throws {
        let v = UInt16(bitPattern: Int16(Obsbot.zoomRange.clamp(units)))
        try set(unit: Obsbot.cameraTerminal, selector: Obsbot.CT.zoomAbsolute.rawValue, [UInt8(v & 0xFF), UInt8(v >> 8)])
    }

    /// (pan, tilt) in degrees, as reported live by the gimbal.
    public func panTilt() throws -> (pan: Double, tilt: Double) {
        let b = try get(unit: Obsbot.cameraTerminal, selector: Obsbot.CT.panTiltAbsolute.rawValue, length: 8)
        let p = Int32(bitPattern: UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24)
        let t = Int32(bitPattern: UInt32(b[4]) | UInt32(b[5]) << 8 | UInt32(b[6]) << 16 | UInt32(b[7]) << 24)
        return (Double(p) / Obsbot.arcsecPerDegree, Double(t) / Obsbot.arcsecPerDegree)
    }

    public func setPanTilt(pan: Double, tilt: Double) throws {
        func le(_ v: Int32) -> [UInt8] { let u = UInt32(bitPattern: v); return [0, 8, 16, 24].map { UInt8((u >> $0) & 0xFF) } }
        let p = Int32((pan * Obsbot.arcsecPerDegree).rounded()), t = Int32((tilt * Obsbot.arcsecPerDegree).rounded())
        try set(unit: Obsbot.cameraTerminal, selector: Obsbot.CT.panTiltAbsolute.rawValue, le(p) + le(t))
    }

    /// Continuous move. pan/tilt direction: -1, 0, +1 (UVC: +pan = clockwise seen from above, +tilt = up).
    /// Speeds: pan 1...80, tilt 1...120. (0, 0) stops.
    public func moveRelative(pan: Int, tilt: Int, panSpeed: Int, tiltSpeed: Int) throws {
        func dir(_ d: Int) -> UInt8 { d > 0 ? 0x01 : d < 0 ? 0xFF : 0x00 }
        let b: [UInt8] = [dir(pan), pan == 0 ? 0 : UInt8(max(1, min(80, panSpeed))),
                          dir(tilt), tilt == 0 ? 0 : UInt8(max(1, min(120, tiltSpeed)))]
        try set(unit: Obsbot.cameraTerminal, selector: Obsbot.CT.panTiltRelative.rawValue, b)
    }

    public func stopMove() throws { try moveRelative(pan: 0, tilt: 0, panSpeed: 0, tiltSpeed: 0) }

    // MARK: focus (standard UVC Camera Terminal: CT_FOCUS_AUTO 0x08, CT_FOCUS_ABSOLUTE 0x06)
    // Tiny SE: absolute range 0...100, step 1, default 0; auto default on. While auto is on the
    // absolute value reads back the last written value, not the lens position.

    public func focusAuto() throws -> Bool {
        try get(unit: Obsbot.cameraTerminal, selector: 0x08, length: 1).first == 1
    }

    public func setFocusAuto(_ on: Bool) throws {
        try set(unit: Obsbot.cameraTerminal, selector: 0x08, [on ? 1 : 0])
    }

    public func focus() throws -> Int {
        let b = try get(unit: Obsbot.cameraTerminal, selector: 0x06, length: 2)
        return Int(UInt16(b[0]) | UInt16(b[1]) << 8)
    }

    public func setFocus(_ v: Int) throws {
        let u = UInt16(max(0, min(100, v)))
        try set(unit: Obsbot.cameraTerminal, selector: 0x06, [UInt8(u & 0xFF), UInt8(u >> 8)])
    }

    public func setAIMode(_ mode: Obsbot.AIWorkMode, framing: UInt8 = 0) throws {
        try set(unit: Obsbot.extensionUnit, selector: Obsbot.XU.aiMode.rawValue, Obsbot.aiModePayload(mode, framing: framing))
    }

    public func setTracking(_ on: Bool) throws { try setAIMode(on ? .human : .none) }

    /// Vendor AI_SET_GIM_SPEED (cmd 0x6484, receiver 0x04): payload float32 roll, pitch, yaw in deg/s.
    /// +yaw = +UVC pan, +pitch = tilt DOWN. (0, 0) stops.
    public func gimbalSpeed(yaw: Float, pitch: Float) throws {
        var pl = [UInt8]()
        for v in [Float(0), pitch, yaw] { withUnsafeBytes(of: v.bitPattern.littleEndian) { pl += $0 } }
        try set(unit: Obsbot.extensionUnit, selector: Obsbot.XU.vendorFrame.rawValue,
                Obsbot.frame(seq: nextSeq(), cmd: 0x6484, receiver: 0x04, payload: pl))
    }

    /// Vendor AI_SET_GIM_MOTOR_DEG (cmd 0x6444, receiver 0x04): absolute angles, payload float32
    /// roll, pitch, yaw. yaw = UVC pan, pitch = -UVC tilt. Same subsystem as gimbalSpeed, so it
    /// also moves that subsystem's hold point (a UVC absolute SET does not, and the gimbal then
    /// drifts back a few degrees toward the old hold point; measured).
    public func gimbalAngles(pan: Double, tilt: Double) throws {
        var pl = [UInt8]()
        for v in [Float(0), Float(-tilt), Float(pan)] { withUnsafeBytes(of: v.bitPattern.littleEndian) { pl += $0 } }
        try set(unit: Obsbot.extensionUnit, selector: Obsbot.XU.vendorFrame.rawValue,
                Obsbot.frame(seq: nextSeq(), cmd: 0x6444, receiver: 0x04, payload: pl))
    }

    private func nextSeq() -> UInt16 { seq = seq >= 0x7FFF ? 1 : seq + 1; return seq }

    public func wake() throws { try set(unit: Obsbot.extensionUnit, selector: Obsbot.XU.vendorFrame.rawValue, Obsbot.wakeFrame(seq: nextSeq())) }
    public func sleep() throws { try set(unit: Obsbot.extensionUnit, selector: Obsbot.XU.vendorFrame.rawValue, Obsbot.sleepFrame(seq: nextSeq())) }
}

extension ClosedRange where Bound == Int {
    public func clamp(_ v: Int) -> Int { Swift.min(upperBound, Swift.max(lowerBound, v)) }
}
