@testable import SMCCore
import XCTest

final class KeyCountTests: XCTestCase {
    func testKeyCountIsBigEndian() {
        // Read on a Mac mini M4 (macOS 27): 0x0559 = 1,369 keys.
        XCTAssertEqual(SMCConnection.keyCount(fromBytes: [0x00, 0x00, 0x05, 0x59]), 1369)
    }

    func testGarbageKeyCountIsZero() {
        XCTAssertEqual(SMCConnection.keyCount(fromBytes: [0x59, 0x05, 0x00, 0x00]), 0)
        XCTAssertEqual(SMCConnection.keyCount(fromBytes: [0x05]), 0)
    }
}
