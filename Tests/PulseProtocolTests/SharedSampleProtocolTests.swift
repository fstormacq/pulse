import Foundation
import XCTest
import PulseProtocol

final class SharedSampleProtocolTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func testTelemetryFromAnOlderDaemonDecodesWithoutTheSample() throws {
        let json = #"{"timestamp":"2026-05-08T08:53:20Z","daemonVersion":"1.3.0","profile":"auto","temperatures":[],"fans":[],"curve":[],"power":[],"safety":{"latched":false,"ceilingCelsius":100},"samplingInterval":2}"#
        let telemetry = try PulseXPCCoding.decode(TelemetryDTO.self, from: Data(json.utf8))
        XCTAssertNil(telemetry.sampleID)
        XCTAssertNil(telemetry.nextSampleAt)
        XCTAssertNil(telemetry.smoothedGroups)
        XCTAssertNil(telemetry.memory)
        XCTAssertEqual(telemetry.pollDelay(now: now, fallback: 2), 2, "an older daemon: its interval, as before")
    }

    func testPollDelayLandsJustAfterTheNextRead() {
        func delay(_ next: TimeInterval?, interval: Int? = 2) -> TimeInterval {
            TelemetryDTO.pollDelay(nextSampleAt: next.map { now.addingTimeInterval($0) }, samplingInterval: interval, now: now, fallback: 2)
        }
        XCTAssertEqual(delay(1.3), 1.3 + TelemetryDTO.pollMargin, accuracy: 0.001)
        XCTAssertEqual(delay(-0.5), TelemetryDTO.minimumPollDelay, "late: ask again soon")
        XCTAssertEqual(delay(30), 3, "never longer than one interval and a second")
        XCTAssertEqual(delay(nil, interval: nil), 2, "no daemon: the fallback")
    }

    func testPowerWattsPrefersTheWholeSystem() {
        var telemetry = TelemetryDTO(timestamp: now, daemonVersion: "2.0.0", profile: "auto", temperatures: [], fans: [], curve: [],
                                     power: [PowerReadingDTO(key: "PDTR", name: "Package Power", value: 4, unit: "W")],
                                     safety: SafetyStateDTO(latched: false, ceilingCelsius: 100, lastTripReason: nil), lastError: nil)
        XCTAssertEqual(telemetry.powerWatts, 4)
        telemetry.power.append(PowerReadingDTO(key: "PSTR", name: "System Power", value: 9, unit: "W"))
        XCTAssertEqual(telemetry.powerWatts, 9)
    }
}
