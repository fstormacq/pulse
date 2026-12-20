import Foundation
import XCTest
@testable import PulseDaemonCore
@testable import SMCCore
import PolicyEngine
import ProductIdentity

/// A safety trip hands the fans back to macOS but keeps the user's profile:
/// set aside in `restore_profile`, restored once the Mac stays cool, never in a
/// loop under sustained load.
final class SafetyProfileRestoreTests: XCTestCase {
    private var configPath: String!

    override func setUp() {
        super.setUp()
        setenv("\(ProductIdentity.environmentPrefix)_SENTRY_DISABLED", "1", 1)
        configPath = NSTemporaryDirectory() + "pulse-test-\(UUID().uuidString).toml"
    }

    override func tearDown() {
        if let configPath { try? FileManager.default.removeItem(atPath: configPath) }
        unsetenv("\(ProductIdentity.environmentPrefix)_SENTRY_DISABLED")
        super.tearDown()
    }

    func testOverheatHandsBackToMacOSAndSetsTheProfileAside() throws {
        let (backend, daemon, _) = makeDaemon()
        try daemon.setFanProfile("performance")
        XCTAssertEqual(backend.values["F0Md"], [1])

        trip(backend, daemon)

        XCTAssertTrue(daemon.safetyGuard.isLatched)
        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertEqual(daemon.config.fan.profile, "auto")
        let saved = DaemonConfig.load(path: configPath).config
        XCTAssertEqual(saved.fan.profile, "auto")
        XCTAssertEqual(saved.fan.restore_profile, "performance", "the profile must survive a daemon restart")
        XCTAssertTrue(daemon.safetyRestoresProfile)
    }

    func testBlindSensorsSetTheActiveCurveAside() throws {
        let (backend, daemon, _) = makeDaemon()
        try daemon.setFanProfile("performance")

        backend.values["Tp01"] = nil
        daemon.evaluateFanSubsystemLocked()

        XCTAssertTrue(daemon.safetyGuard.isLatched)
        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertEqual(daemon.config.fan.restore_profile, "performance")
    }

    func testCoolDownRestoresTheProfileOnlyAfterTheQuietPeriod() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("performance")
        trip(backend, daemon)

        backend.setTemperature(100)  // Tp01 releases at 105
        daemon.evaluateFanSubsystemLocked()
        XCTAssertFalse(daemon.safetyGuard.isLatched)
        XCTAssertEqual(daemon.config.fan.profile, "auto")

        clock.advance(59)
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(daemon.config.fan.profile, "auto", "no restore before 60 s of calm")

        clock.advance(1)
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(daemon.config.fan.profile, "performance")
        XCTAssertNil(daemon.config.fan.restore_profile)
        XCTAssertNil(DaemonConfig.load(path: configPath).config.fan.restore_profile)

        backend.writes.removeAll()
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(backend.values["F0Md"], [1], "the curve takes the fan again")
        XCTAssertTrue(backend.writes.contains { $0.key == "F0Tg" })
    }

    func testAWarmReadingRestartsTheQuietPeriod() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("performance")
        trip(backend, daemon)
        backend.setTemperature(100)
        daemon.evaluateFanSubsystemLocked()

        clock.advance(30)
        backend.setTemperature(106)  // above the release threshold, below the ceiling
        daemon.evaluateFanSubsystemLocked()
        backend.setTemperature(100)
        clock.advance(59)
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(daemon.config.fan.profile, "auto")

        clock.advance(1)
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(daemon.config.fan.profile, "performance")
    }

    func testATripDuringTheQuietPeriodCancelsTheRestore() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("performance")
        trip(backend, daemon)
        backend.setTemperature(100)
        daemon.evaluateFanSubsystemLocked()

        clock.advance(20)
        try daemon.setFanManual(index: 0, rpm: 2000, force: false)
        trip(backend, daemon)
        backend.setTemperature(100)
        for _ in 0..<5 {
            clock.advance(60)
            daemon.evaluateFanSubsystemLocked()
        }

        XCTAssertFalse(daemon.safetyGuard.isLatched)
        XCTAssertEqual(daemon.config.fan.profile, "auto")
        XCTAssertEqual(daemon.config.fan.restore_profile, "performance", "kept on disk for the user")
    }

    func testRepeatedTripsStopRestoringTheProfile() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("performance")
        trip(backend, daemon)
        backend.setTemperature(100)
        daemon.evaluateFanSubsystemLocked()
        clock.advance(60)
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(daemon.config.fan.profile, "performance", "the first trip restores")
        daemon.evaluateFanSubsystemLocked()

        // Sustained load: the restored curve trips again within 10 minutes.
        clock.advance(120)
        trip(backend, daemon)
        backend.setTemperature(100)
        for _ in 0..<5 {
            clock.advance(60)
            daemon.evaluateFanSubsystemLocked()
        }

        XCTAssertEqual(daemon.config.fan.profile, "auto")
        XCTAssertEqual(daemon.config.fan.restore_profile, "performance")
        XCTAssertEqual(daemon.lastError, "profile not restored after repeated safety trips; reselect it manually")
    }

    func testTripsFarApartStillRestore() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("performance")
        trip(backend, daemon)
        backend.setTemperature(100)
        daemon.evaluateFanSubsystemLocked()
        clock.advance(60)
        daemon.evaluateFanSubsystemLocked()
        daemon.evaluateFanSubsystemLocked()

        clock.advance(FanSafetyGuard.repeatedTripWindowSeconds)
        trip(backend, daemon)
        backend.setTemperature(100)
        daemon.evaluateFanSubsystemLocked()
        clock.advance(60)
        daemon.evaluateFanSubsystemLocked()

        XCTAssertEqual(daemon.config.fan.profile, "performance")
    }

    func testAnExplicitChoiceDuringTheLatchIsFinal() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("performance")
        trip(backend, daemon)

        try daemon.setFanProfile("auto")
        backend.setTemperature(100)
        daemon.evaluateFanSubsystemLocked()
        clock.advance(120)
        daemon.evaluateFanSubsystemLocked()

        XCTAssertEqual(daemon.config.fan.profile, "auto")
        XCTAssertNil(daemon.config.fan.restore_profile)
    }

    func testRepeatedFanWriteFailuresHandBackWithoutResuming() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("performance")
        backend.failingWriteKeys = ["F0Tg"]

        for tick in 1...3 {
            backend.values["F0Md"] = [0]  // macOS took the fan back: the curve must rewrite
            daemon.evaluateFanSubsystemLocked()
            if tick < 3 { XCTAssertEqual(daemon.config.fan.profile, "performance") }
        }

        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertEqual(daemon.config.fan.profile, "auto")
        XCTAssertEqual(daemon.config.fan.restore_profile, "performance")
        XCTAssertFalse(daemon.safetyGuard.isLatched, "not thermal: manual commands stay available")
        XCTAssertTrue(daemon.lastError?.contains("fan control failed 3 times in a row") ?? false, "\(daemon.lastError ?? "nil")")

        backend.failingWriteKeys = []
        for _ in 0..<3 {
            clock.advance(60)
            daemon.evaluateFanSubsystemLocked()
        }
        XCTAssertEqual(daemon.config.fan.profile, "auto", "no automatic resume")
        XCTAssertEqual(backend.values["F0Md"], [0])
    }

    func testAStressTestEndingDuringTheTripLeavesTheRestoreToTheGuard() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("balanced")
        let stressTest = UUID()
        try daemon.setFanProfile("performance", temporaryFor: stressTest)
        trip(backend, daemon)
        XCTAssertEqual(daemon.config.fan.restore_profile, "balanced", "the original, not the curve under test")
        backend.writes.removeAll()

        daemon.fanLeaseConnectionEnded(owner: stressTest)
        daemon.queue.sync {}  // the end of a connection is handled asynchronously

        XCTAssertTrue(backend.writes.isEmpty, "no curve re-applied then handed back again: \(backend.writes)")
        XCTAssertNil(daemon.temporaryProfile)
        XCTAssertEqual(daemon.config.fan.profile, "auto", "no curve on a hot Mac")
        XCTAssertEqual(backend.values["F0Md"], [0])

        backend.setTemperature(100)
        daemon.evaluateFanSubsystemLocked()
        clock.advance(60)
        daemon.evaluateFanSubsystemLocked()

        XCTAssertEqual(daemon.config.fan.profile, "balanced")
        XCTAssertNil(daemon.config.fan.restore_profile)
    }

    func testAStressTestEndingDuringTheQuietPeriodLeavesTheRestoreToTheGuard() throws {
        let (backend, daemon, clock) = makeDaemon()
        try daemon.setFanProfile("balanced")
        let stressTest = UUID()
        try daemon.setFanProfile("performance", temporaryFor: stressTest)
        trip(backend, daemon)
        backend.setTemperature(100)
        daemon.evaluateFanSubsystemLocked()
        XCTAssertFalse(daemon.safetyGuard.isLatched)

        daemon.fanLeaseConnectionEnded(owner: stressTest)
        daemon.queue.sync {}
        XCTAssertEqual(daemon.config.fan.profile, "auto", "the quiet period still runs")

        clock.advance(60)
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(daemon.config.fan.profile, "balanced")
    }

    // MARK: Helpers

    /// Two ticks at 111 °C on the Tp01 hot spot (ceiling 110).
    private func trip(_ backend: PulseFakeSMC, _ daemon: PulseDaemon) {
        backend.setTemperature(111)
        daemon.evaluateFanSubsystemLocked()
        daemon.evaluateFanSubsystemLocked()
        XCTAssertTrue(daemon.safetyGuard.isLatched)
    }

    /// One fan (1000–4900 RPM) and one readable `Tp01` sensor at 60 °C.
    private func makeDaemon() -> (backend: PulseFakeSMC, daemon: PulseDaemon, clock: TestClock) {
        let backend = PulseFakeSMC()
        backend.values["F0Md"] = [0]
        backend.values["F0Tg"] = FanController.float32LittleEndianBytes(0)
        backend.values["F0Mn"] = FanController.float32LittleEndianBytes(1000)
        backend.values["F0Mx"] = FanController.float32LittleEndianBytes(4900)
        backend.setTemperature(60)
        let daemon = PulseDaemon(
            backend: backend,
            reader: SensorReader(backend: backend),
            capabilities: Capabilities(
                fans: [FanCapability(index: 0, actualKey: "F0Ac", targetKey: "F0Tg", minimumKey: "F0Mn", maximumKey: "F0Mx", modeKey: "F0Md")],
                ftstAvailable: false
            ),
            configPath: configPath
        )
        let clock = TestClock()
        daemon.now = { clock.date }
        return (backend, daemon, clock)
    }
}
