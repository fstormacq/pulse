import SMCCore
import XCTest

final class SystemChargeLimitTests: XCTestCase {
    func testReadsTheFirstByte() {
        // MacBook Pro M1 Pro, macOS 27.2, limit 80% in System Settings.
        XCTAssertEqual(SystemChargeLimit.percent(fromBytes: [0x50, 0x05, 0x05]), 80)
        XCTAssertEqual(SystemChargeLimit.percent(fromBytes: [0x5A]), 90)
    }

    func testNoLimitOrGarbageIsNil() {
        XCTAssertNil(SystemChargeLimit.percent(fromBytes: [0x64, 0x05, 0x05]), "100%: no limit")
        XCTAssertNil(SystemChargeLimit.percent(fromBytes: [0x00]))
        XCTAssertNil(SystemChargeLimit.percent(fromBytes: [0xFF]))
        XCTAssertNil(SystemChargeLimit.percent(fromBytes: []))
    }
}
