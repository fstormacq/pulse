import XCTest
@testable import PulseProtocol

final class PulseMemoryTests: XCTestCase {
    private let gb = MemoryStatus.gigabyte

    func testUsedIsAppWiredAndCompressed() {
        let memory = MemoryStatus(totalBytes: 16 * gb, appBytes: 4 * gb, wiredBytes: 2 * gb, compressedBytes: 2 * gb,
                                  swapUsedBytes: 0, swapTotalBytes: 0)
        XCTAssertEqual(memory.usedBytes, 8 * gb)
        XCTAssertEqual(memory.usedPercent, 50)
        XCTAssertEqual(memory.freeBytes, 8 * gb)
    }

    func testPressureLevels() {
        XCTAssertEqual(MemoryPressure(level: 0), .normal)
        XCTAssertEqual(MemoryPressure(level: 1), .normal)
        XCTAssertEqual(MemoryPressure(level: 2), .warning)
        XCTAssertEqual(MemoryPressure(level: 4), .critical)
    }

    func testLiveReadingIsPlausible() throws {
        let memory = try XCTUnwrap(MemoryStatus.current())
        XCTAssertEqual(memory.totalBytes, Double(ProcessInfo.processInfo.physicalMemory))
        XCTAssertGreaterThan(memory.usedBytes, 0)
        XCTAssertLessThanOrEqual(memory.usedBytes, memory.totalBytes)
        XCTAssertLessThanOrEqual(memory.swapUsedBytes, memory.swapTotalBytes)
    }

    func testJSONUsesBytesAndPressureName() throws {
        let data = try JSONEncoder().encode(MemoryStatus.sample)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["pressure"] as? String, "normal")
        XCTAssertEqual(object["usedBytes"] as? Double, 11.5 * gb)
    }
}
