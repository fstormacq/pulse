import Foundation
import XCTest
@testable import PulseDaemonCore
@testable import SMCCore
import PolicyEngine

/// `reloadConfig` applies what the file now says about the fans, and an error
/// stays visible until what it describes is over.
final class ReloadAndErrorTests: XCTestCase {
    private var configPath: String!

    override func setUp() {
        super.setUp()
        configPath = NSTemporaryDirectory() + "pulse-reload-\(UUID().uuidString).toml"
    }

    override func tearDown() {
        if let configPath { try? FileManager.default.removeItem(atPath: configPath) }
        super.tearDown()
    }

    // MARK: Reload

    func testReloadingToAutoHandsTheFansBack() throws {
        for file in ["[fan]\nprofile = \"auto\"\n", "[safety]\ntemp_ceiling = \"boom\"\n"] {
            let (backend, daemon) = makeDaemon()
            try daemon.setFanProfile("performance")
            XCTAssertEqual(backend.values["F0Md"], [1])

            try file.write(toFile: configPath, atomically: true, encoding: .utf8)
            daemon.reloadConfig()

            XCTAssertEqual(backend.values["F0Md"], [0], file)
            XCTAssertEqual(daemon.telemetry().profile, "auto")
            try FileManager.default.removeItem(atPath: configPath)
        }
    }

    func testAFanThatRefusesAtReloadIsRetried() throws {
        let (backend, daemon) = makeDaemon()
        try daemon.setFanProfile("performance")
        try "[fan]\nprofile = \"auto\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        backend.failingWriteKeys = ["F0Md"]
        daemon.reloadConfig()
        XCTAssertEqual(backend.values["F0Md"], [1])
        XCTAssertNotNil(daemon.daemonStatus().lastError)

        backend.failingWriteKeys = []
        daemon.evaluateFanSubsystemLocked()

        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertNil(daemon.daemonStatus().lastError, "over once the fan is back")
    }

    func testReloadingKeepsACurveOrAManualSpeedRunning() throws {
        let (backend, daemon) = makeDaemon()
        try daemon.setFanProfile("performance")
        daemon.reloadConfig()
        XCTAssertEqual(backend.values["F0Md"], [1])

        try daemon.setFanAuto(index: nil)
        try daemon.setFanManual(index: 0, rpm: 2500, force: false)
        daemon.reloadConfig()
        XCTAssertEqual(backend.values["F0Md"], [1])
        XCTAssertEqual(daemon.telemetry().profile, "manual")
    }

    // MARK: Errors

    func testTheBatteryTimerKeepsAFanError() throws {
        let (backend, daemon) = makeDaemon()
        try daemon.setFanProfile("performance")
        backend.failingWriteKeys = ["F0Tg"]
        for _ in 0..<3 {
            backend.values["F0Md"] = [0]
            daemon.evaluateFanSubsystemLocked()
        }
        daemon.evaluateBatteryLocked()
        XCTAssertTrue(daemon.telemetry().lastError?.contains("reselect it") ?? false)
        XCTAssertTrue(daemon.daemonStatus().lastError?.contains("reselect it") ?? false)

        backend.failingWriteKeys = []
        try daemon.setFanProfile("performance")
        XCTAssertNil(daemon.telemetry().lastError, "the user chose again and the curve runs")
    }

    func testChoosingAutoClearsAFanErrorNotABatteryOne() throws {
        let (_, daemon) = makeDaemon()
        for choose: (PulseDaemon) throws -> Void in [{ try $0.setFanAuto(index: nil) }, { try $0.setFanProfile("auto") }] {
            daemon.lastError = "fan"
            daemon.batteryError = "battery"
            XCTAssertEqual(daemon.telemetry().lastError, "fan")
            try choose(daemon)
            XCTAssertEqual(daemon.telemetry().lastError, "battery")
        }
        daemon.evaluateBatteryLocked()
        XCTAssertNil(daemon.telemetry().lastError)
    }

    // MARK: Update check

    func testOnlyASuccessfulAnswerNamesARelease() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        func response(_ status: Int) -> URLResponse? { HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) }
        let body = Data(#"{"tag_name": "2.1.0"}"#.utf8)
        XCTAssertEqual(PulseDaemon.releaseTag(data: body, response: response(200)), "2.1.0")
        XCTAssertNil(PulseDaemon.releaseTag(data: body, response: response(403)))
        XCTAssertNil(PulseDaemon.releaseTag(data: Data("{}".utf8), response: response(200)))
        XCTAssertNil(PulseDaemon.releaseTag(data: nil, response: nil))
    }

    // MARK: Helpers

    private func makeDaemon() -> (backend: PulseFakeSMC, daemon: PulseDaemon) {
        let backend = PulseFakeSMC()
        backend.values["F0Md"] = [0]
        backend.values["F0Tg"] = FanController.float32LittleEndianBytes(0)
        backend.values["F0Mn"] = FanController.float32LittleEndianBytes(1000)
        backend.values["F0Mx"] = FanController.float32LittleEndianBytes(4900)
        backend.setTemperature(70)
        let daemon = PulseDaemon(
            backend: backend,
            reader: SensorReader(backend: backend),
            capabilities: Capabilities(
                fans: [FanCapability(index: 0, actualKey: "F0Ac", targetKey: "F0Tg", minimumKey: "F0Mn", maximumKey: "F0Mx", modeKey: "F0Md")],
                ftstAvailable: false
            ),
            configPath: configPath
        )
        return (backend, daemon)
    }
}
