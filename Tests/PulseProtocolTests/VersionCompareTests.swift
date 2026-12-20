import XCTest
@testable import PulseProtocol

final class VersionCompareTests: XCTestCase {
    func testAdapterRequestsRemainCompatibleWithOlderClients() throws {
        let legacy = try PulseXPCCoding.decode(SetEnabledRequestDTO.self, from: Data(#"{"enabled":false}"#.utf8))
        XCTAssertEqual(legacy, SetEnabledRequestDTO(enabled: false))
        let request = SetEnabledRequestDTO(enabled: false, dischargeTarget: 40)
        XCTAssertEqual(try PulseXPCCoding.decode(SetEnabledRequestDTO.self, from: PulseXPCCoding.encode(request)), request)
    }

    func testOldBatteryStatusDoesNotAdvertiseSupervisedDischarge() throws {
        let data = Data(#"{"timestamp":"2026-06-08T00:00:00Z","chargingControlSupported":true,"adapterControlSupported":true,"configuredLimit":"100","lowerBound":100,"upperBound":100,"sleepPolicy":"strict"}"#.utf8)
        let status = try PulseXPCCoding.decode(BatteryStatusDTO.self, from: data)
        XCTAssertNil(status.foregroundDischargeSupported)
        XCTAssertTrue(status.adapterControlSupported)
    }

    func testNewerDetection() {
        XCTAssertTrue(PulseProtocolInfo.isVersion("0.1.7", newerThan: "0.1.6"))
        XCTAssertTrue(PulseProtocolInfo.isVersion("0.2.0", newerThan: "0.1.9"))
        XCTAssertTrue(PulseProtocolInfo.isVersion("1.0.0", newerThan: "0.9.9"))
        XCTAssertTrue(PulseProtocolInfo.isVersion("v0.1.7", newerThan: "0.1.6"), "leading v tolerated")
        XCTAssertTrue(PulseProtocolInfo.isVersion("0.1.10", newerThan: "0.1.9"), "numeric not lexical")
    }

    func testNotNewer() {
        XCTAssertFalse(PulseProtocolInfo.isVersion("0.1.6", newerThan: "0.1.6"), "equal is not newer")
        XCTAssertFalse(PulseProtocolInfo.isVersion("0.1.5", newerThan: "0.1.6"))
        XCTAssertFalse(PulseProtocolInfo.isVersion("0.1.6", newerThan: "0.1.6.0"), "trailing zero equal")
    }

    func testGarbageFailsClosed() {
        XCTAssertFalse(PulseProtocolInfo.isVersion("garbage", newerThan: "0.1.6"))
        XCTAssertFalse(PulseProtocolInfo.isVersion("0.1.x", newerThan: "0.1.6"))
        XCTAssertFalse(PulseProtocolInfo.isVersion("", newerThan: "0.1.6"))
    }

    func testPingDTOBackwardCompatibleDecode() throws {
        let json = Data(#"{"ok":true,"version":"0.1.5","timestamp":"2026-06-08T00:00:00Z"}"#.utf8)
        let ping = try PulseXPCCoding.decode(PingDTO.self, from: json)
        XCTAssertNil(ping.latestVersion)
        XCTAssertEqual(ping.version, "0.1.5")
    }

    func testDevelopmentBuildsNeverCompare() {
        XCTAssertTrue(PulseProtocolInfo.isRelease("1.0.0"))
        XCTAssertTrue(PulseProtocolInfo.isRelease("v1.2.3"))
        XCTAssertFalse(PulseProtocolInfo.isRelease("0.0.0-dev"))
        XCTAssertFalse(PulseProtocolInfo.isRelease(""))
        XCTAssertFalse(PulseProtocolInfo.isRelease("1..0"))
        XCTAssertFalse(PulseProtocolInfo.isVersion("1.0.1", newerThan: "0.0.0-dev"), "a dev build is never offered an update")
        XCTAssertFalse(PulseProtocolInfo.isVersion("0.0.0-dev", newerThan: "1.0.0"), "nor seen as newer than a release")
    }

    func testProductVersionIsDevelopmentOrRelease() {
        let version = PulseProtocolInfo.version
        XCTAssertTrue(version == "0.0.0-dev" || PulseProtocolInfo.isRelease(version), version)
    }
}
