import XCTest
@testable import ObsbotKit

final class ProtocolTests: XCTestCase {
    // Reference frames from Tiny4Linux (sleep.rs), also accepted by the real camera.
    func testWakeFrameMatchesReference() {
        let f = Obsbot.wakeFrame(seq: 0x00A5)
        XCTAssertEqual(Array(f.prefix(20)), [0xAA, 0x25, 0xA5, 0x00, 0x0C, 0x00, 0x5F, 0xEF, 0x0A, 0x02,
                                             0xC2, 0xA0, 0x04, 0x00, 0xBE, 0x07, 0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(f.count, 60)
        XCTAssertTrue(f[20...].allSatisfy { $0 == 0 })
    }

    func testSleepFrameMatchesReference() {
        let f = Obsbot.sleepFrame(seq: 0x0042)
        XCTAssertEqual(Array(f.prefix(20)), [0xAA, 0x25, 0x42, 0x00, 0x0C, 0x00, 0xEA, 0x63, 0x0A, 0x02,
                                             0xC2, 0xA0, 0x04, 0x00, 0xBF, 0xFB, 0x01, 0x00, 0x00, 0x00])
    }

    func testAIModePayload() {
        XCTAssertEqual(Array(Obsbot.aiModePayload(.human).prefix(4)), [0x16, 0x02, 0x02, 0x00])
        XCTAssertEqual(Array(Obsbot.aiModePayload(.none).prefix(4)), [0x16, 0x02, 0x00, 0x00])
        XCTAssertEqual(Obsbot.aiModePayload(.human).count, 60)
    }

    func testStatusDecoding() {
        // Captured from the device: asleep, AI off.
        let hex = "27 00 01 02 00 00 00 01 02 03 78 00 00 01 01 3e 00 00 00 00 01 00 04 00 00 01 03 01 00 00 00 1e 00 03 10 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00 00"
        var bytes = hex.split(separator: " ").map { UInt8($0, radix: 16)! }
        var s = Obsbot.Status(bytes)!
        XCTAssertFalse(s.awake); XCTAssertTrue(s.aiOff); XCTAssertFalse(s.humanTracking)
        bytes[0x02] = 0; bytes[0x18] = 2
        s = Obsbot.Status(bytes)!
        XCTAssertTrue(s.awake); XCTAssertTrue(s.humanTracking)
    }

    func testZoomRatio() {
        XCTAssertEqual(Obsbot.zoomRatio(0), 1.0)
        XCTAssertEqual(Obsbot.zoomRatio(4), 2.0)
        XCTAssertEqual(Obsbot.zoomRatio(12), 4.0)
    }
}
