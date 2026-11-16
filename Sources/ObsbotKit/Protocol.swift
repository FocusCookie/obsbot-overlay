import Foundation

/// Wire protocol of the OBSBOT Tiny SE (USB 3564:FEFF, firmware 6.4.4.1; internally a
/// "Tiny 2 Lite"). Everything here was verified on the device unless noted.
///
/// Transport: UVC class requests on endpoint 0 to the VideoControl interface (0).
///   GET: bmRequestType 0xA1, SET: 0x21. wValue = selector << 8, wIndex = unitID << 8.
public enum Obsbot {
    public static let vendorID = 0x3564
    public static let productID = 0xFEFF

    public static let videoControlInterface: UInt16 = 0
    public static let cameraTerminal: UInt8 = 1
    public static let extensionUnit: UInt8 = 2 // GUID 9A1E7291-6843-4683-6D92-39BC7906EE49

    public enum Request: UInt8 {
        case setCur = 0x01, getCur = 0x81, getMin = 0x82, getMax = 0x83, getLen = 0x85, getInfo = 0x86
    }

    /// Standard UVC Camera Terminal selectors.
    public enum CT: UInt8 {
        case zoomAbsolute = 0x0B      // int16, 0...12 = 1.0x...4.0x (ratio = 1 + v/4)
        case panTiltAbsolute = 0x0D   // int32 pan, int32 tilt, arc-seconds (3600 = 1 deg)
        case panTiltRelative = 0x0E   // [panDir, panSpeed 1-80, tiltDir, tiltSpeed 1-120]
    }

    /// Vendor extension-unit selectors (all 60 bytes).
    public enum XU: UInt8 {
        case vendorFrame = 2   // "V3" framed commands (wake/sleep, gimbal, ...)
        case aiMode = 6        // SET: [0x16, 0x02, workMode, framing]; GET: status block
    }

    public static let xuLength = 60
    public static let zoomRange: ClosedRange<Int> = 0...12
    public static let arcsecPerDegree = 3600.0

    public static func zoomRatio(_ units: Int) -> Double { 1.0 + Double(units) / 4.0 }

    // MARK: AI mode (XU selector 6)

    public enum AIWorkMode: UInt8 { case none = 0, group = 1, human = 2, hand = 3, whiteboard = 4, desk = 5 }

    /// 60-byte payload for XU selector 6 that sets the AI mode. human + framing 0 = normal tracking.
    public static func aiModePayload(_ mode: AIWorkMode, framing: UInt8 = 0) -> [UInt8] {
        var b = [UInt8](repeating: 0, count: xuLength)
        b[0] = 0x16; b[1] = 0x02; b[2] = mode.rawValue; b[3] = mode == .human ? framing : 0
        return b
    }

    // MARK: Vendor "V3" frames (XU selector 2)

    /// CRC-16/USB: poly 0xA001 reflected, init 0xFFFF, xorout 0xFFFF.
    public static func crc16usb<C: Collection>(_ data: C) -> UInt16 where C.Element == UInt8 {
        var crc: UInt16 = 0xFFFF
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xA001 : crc >> 1 }
        }
        return crc ^ 0xFFFF
    }

    /// Build a 60-byte V3 frame:
    /// [0xAA, flags, seq(le16), 12(le16), hdrCRC(le16), sender 0x0A, receiver, cmd(le16)]
    /// then, if there is a payload: [len(le16), payloadCRC(le16), payload...].
    /// Both CRCs are computed with their own CRC field zeroed.
    public static func frame(seq: UInt16, cmd: UInt16, receiver: UInt8, payload: [UInt8], flags: UInt8 = 0x25) -> [UInt8] {
        precondition(payload.count <= xuLength - 16)
        var f = [UInt8](repeating: 0, count: xuLength)
        f[0] = 0xAA; f[1] = flags
        f[2] = UInt8(seq & 0xFF); f[3] = UInt8(seq >> 8)
        f[4] = 12; f[5] = 0
        f[8] = 0x0A; f[9] = receiver
        f[10] = UInt8(cmd & 0xFF); f[11] = UInt8(cmd >> 8)
        let h = crc16usb(f[0..<12]); f[6] = UInt8(h & 0xFF); f[7] = UInt8(h >> 8)
        if !payload.isEmpty {
            f[12] = UInt8(payload.count & 0xFF); f[13] = UInt8(payload.count >> 8)
            f.replaceSubrange(16..<(16 + payload.count), with: payload)
            let c = crc16usb(f[12..<(16 + payload.count)]); f[14] = UInt8(c & 0xFF); f[15] = UInt8(c >> 8)
        }
        return f
    }

    /// CAM_SET_DEV_STATUS (cmd 0xA0C2, receiver 0x02): payload 0 = wake ("run"), 1 = sleep.
    public static func wakeFrame(seq: UInt16) -> [UInt8] { frame(seq: seq, cmd: 0xA0C2, receiver: 0x02, payload: [0, 0, 0, 0]) }
    public static func sleepFrame(seq: UInt16) -> [UInt8] { frame(seq: seq, cmd: 0xA0C2, receiver: 0x02, payload: [1, 0, 0, 0]) }

    // MARK: Status block (GET_CUR on XU selector 6)

    public struct Status: Equatable, Sendable {
        public var awake: Bool
        public var aiWorkMode: UInt8   // offset 0x18
        public var aiFraming: UInt8    // offset 0x1C
        public var zoomPercentByte: UInt8 // offset 0x04 (same 0...12 scale on this model)
        public var raw: [UInt8]

        /// Human tracking is active (any framing). Group/hand/desk/whiteboard count as "other AI".
        public var humanTracking: Bool { aiWorkMode == AIWorkMode.human.rawValue }
        public var aiOff: Bool { aiWorkMode == 0 }

        public init?(_ bytes: [UInt8]) {
            guard bytes.count >= 0x1D else { return nil }
            awake = bytes[0x02] == 0
            aiWorkMode = bytes[0x18]
            aiFraming = bytes[0x1C]
            zoomPercentByte = bytes[0x04]
            raw = bytes
        }
    }
}
