import Foundation
import XCTest
@testable import PulseDaemonCore
@testable import SMCCore
import PolicyEngine

/// The config file is the user's: the daemon never replaces one it cannot read,
/// and never keeps in memory a change it could not save.
final class ConfigProtectionTests: XCTestCase {
    private var configPath: String!
    private let unreadable = """
    [safety]
    temp_ceiling = "boom"

    [[fan.curves]]
    name = "mine"
    points = [[60, "20%"], [95, "max"]]
    """

    override func setUp() {
        super.setUp()
        configPath = NSTemporaryDirectory() + "pulse-protect-\(UUID().uuidString).toml"
    }

    override func tearDown() {
        if let configPath { try? FileManager.default.removeItem(atPath: configPath) }
        super.tearDown()
    }

    // MARK: A file that fails to parse

    func testChoicesAreRefusedAndTheUnreadableFileIsKept() throws {
        let (backend, daemon) = try makeDaemon(config: unreadable)
        XCTAssertNotNil(daemon.configError)

        XCTAssertThrowsError(try daemon.setFanProfile("performance")) { error in
            XCTAssertTrue(String(describing: error).contains(self.configPath), "names the file: \(error)")
        }
        XCTAssertThrowsError(try daemon.setFanProfile("performance", temporaryFor: UUID()))
        XCTAssertThrowsError(try daemon.setChargeLimit("80"))
        XCTAssertThrowsError(try daemon.setSamplingInterval(4))
        XCTAssertThrowsError(try daemon.setSamplingInterval(4, onBattery: true))

        XCTAssertEqual(try file(), unreadable)
        XCTAssertEqual(daemon.config, DaemonConfig(), "nothing half applied")
        XCTAssertNil(daemon.temporaryProfile)
        XCTAssertEqual(backend.values["F0Md"], [0], "macOS keeps the fan")
    }

    func testAutoStillHandsTheFansBackWithoutTouchingTheFile() throws {
        for handBack: (PulseDaemon) throws -> Void in [{ try $0.setFanAuto(index: nil) }, { try $0.setFanProfile("auto") }] {
            let (backend, daemon) = try makeDaemon(config: unreadable)
            try daemon.setFanManual(index: 0, rpm: 2500, force: false)
            XCTAssertEqual(backend.values["F0Md"], [1])

            try handBack(daemon)

            XCTAssertEqual(backend.values["F0Md"], [0])
            XCTAssertEqual(daemon.telemetry().profile, "auto")
            XCTAssertEqual(try file(), unreadable)
        }
    }

    func testASafetyTripHandsTheFansBackWithoutTouchingTheFile() throws {
        let (backend, daemon) = try makeDaemon(config: "[fan]\nprofile = \"performance\"\n")
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(backend.values["F0Md"], [1])
        // The file breaks while the daemon runs, and is reported as such.
        try unreadable.write(toFile: configPath, atomically: true, encoding: .utf8)
        daemon.configError = "failed to parse"

        backend.setTemperature(115)
        daemon.evaluateFanSubsystemLocked()
        daemon.evaluateFanSubsystemLocked()

        XCTAssertTrue(daemon.safetyGuard.isLatched)
        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertEqual(daemon.config.fan.profile, "auto")
        XCTAssertEqual(try file(), unreadable)
    }

    // MARK: A write that fails

    func testAFailedWriteChangesNothing() throws {
        let (backend, daemon) = try makeDaemon()
        // A directory in the file's place: every write fails.
        try FileManager.default.createDirectory(atPath: configPath, withIntermediateDirectories: true)

        XCTAssertThrowsError(try daemon.setSamplingInterval(4))
        XCTAssertThrowsError(try daemon.setChargeLimit("80"))
        XCTAssertThrowsError(try daemon.setFanProfile("performance", temporaryFor: UUID()))
        XCTAssertThrowsError(try daemon.upsertFanCurve(FanCurvePresets.balanced.renamed("copy"), activate: false))

        XCTAssertEqual(daemon.config, DaemonConfig())
        XCTAssertNil(daemon.temporaryProfile)
        XCTAssertEqual(backend.values["F0Md"], [0])
    }

    // MARK: Values that used to break the file or the daemon

    func testAChargeLimitWithANewlineStaysReadable() throws {
        let (_, daemon) = try makeDaemon()
        try daemon.setChargeLimit(" 80\n")
        XCTAssertEqual(daemon.config.battery.limit, "80")
        let loaded = DaemonConfig.load(path: configPath)
        XCTAssertNil(loaded.error)
        XCTAssertEqual(loaded.config.battery.limit, "80")
    }

    func testEveryStringIsEscaped() throws {
        var config = DaemonConfig()
        config.battery.limit = "8\"0"
        config.battery.sleep_policy = "a\\b"
        config.fan.profile = "line\nbreak"
        try config.write(toPath: configPath)
        let loaded = DaemonConfig.load(path: configPath)
        XCTAssertNil(loaded.error)
        XCTAssertEqual(loaded.config, config)
    }

    func testIntervalsNoIntCanHoldAreClamped() throws {
        for (text, expected) in [("nan", 2), ("inf", 2), ("-inf", 2), ("1e300", 5), ("-1e300", 1), ("3.4", 3), ("0", 1)] {
            let (_, daemon) = try makeDaemon(config: "[fan]\ninterval = \(text)\nbattery_interval = \(text)\n")
            XCTAssertNil(daemon.configError, text)
            XCTAssertEqual(daemon.config.fan.interval, expected, text)
            XCTAssertEqual(daemon.config.fan.battery_interval, expected, text)
        }
    }

    // MARK: Helpers

    private func file() throws -> String { try String(contentsOfFile: configPath, encoding: .utf8) }

    private func makeDaemon(config: String? = nil) throws -> (backend: PulseFakeSMC, daemon: PulseDaemon) {
        if let config { try config.write(toFile: configPath, atomically: true, encoding: .utf8) }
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

private extension FanCurveSpec {
    func renamed(_ name: String) -> FanCurveSpec {
        var copy = self
        copy.name = name
        return copy
    }
}
