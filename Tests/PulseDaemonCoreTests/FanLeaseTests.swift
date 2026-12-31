import Foundation
import XCTest
@testable import PulseDaemonCore
@testable import SMCCore
import PolicyEngine
import ProductIdentity
import PulseProtocol

/// The app's fan lease: curves run while an app holds it, the fans go back to
/// macOS when the last holder disconnects, and the saved profile survives.
final class FanLeaseTests: XCTestCase {
    private var configPath: String!
    private let app = UUID()
    private let otherApp = UUID()
    private let cli = UUID()

    override func setUp() {
        super.setUp()
        setenv("\(ProductIdentity.environmentPrefix)_SENTRY_DISABLED", "1", 1)
        configPath = NSTemporaryDirectory() + "pulse-lease-\(UUID().uuidString).toml"
    }

    override func tearDown() {
        if let configPath { try? FileManager.default.removeItem(atPath: configPath) }
        unsetenv("\(ProductIdentity.environmentPrefix)_SENTRY_DISABLED")
        super.tearDown()
    }

    // MARK: Losing the lease

    func testLosingTheLastLeaseHandsEveryFanBackAndKeepsTheSavedProfile() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        XCTAssertEqual(modes(backend), [1, 1], "both fans under the curve")

        disconnect(app, from: daemon)

        XCTAssertEqual(modes(backend), [0, 0], "macOS runs every fan")
        XCTAssertEqual(daemon.config.fan.profile, "flat", "the saved profile is untouched")
        XCTAssertEqual(reloadedConfig().fan.profile, "flat", "and so is the file")
        let telemetry = daemon.telemetry()
        XCTAssertEqual(telemetry.profile, "auto", "telemetry says who runs the fans")
        XCTAssertEqual(telemetry.fanLease?.pausedProfile, "flat")
        XCTAssertEqual(telemetry.fanLease?.holders, 0)
        XCTAssertTrue(telemetry.curve.isEmpty)

        backend.writes.removeAll()
        for _ in 0..<5 { daemon.evaluateFanSubsystemLocked() }
        XCTAssertTrue(backend.writes.isEmpty, "ticks leave the fans alone: \(backend.writes)")
    }

    func testRetakingTheLeaseResumesTheSavedCurve() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        disconnect(app, from: daemon)
        XCTAssertEqual(modes(backend), [0, 0])

        let relaunched = UUID()
        try daemon.setFanLease(.hold, owner: relaunched)

        XCTAssertEqual(modes(backend), [1, 1], "the curve is back at once")
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2950, accuracy: 0.5)
        XCTAssertEqual(daemon.telemetry(leaseOwner: relaunched).fanLease, FanLeaseDTO(held: true, followsApp: true, holders: 1))
        XCTAssertEqual(daemon.telemetry().profile, "flat")
    }

    func testAGracefulReleaseHandsTheFansBackWithoutWaitingForTheConnection() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)

        try daemon.setFanLease(.release, owner: app)

        XCTAssertEqual(modes(backend), [0, 0])
        XCTAssertEqual(daemon.config.fan.profile, "flat")
        XCTAssertTrue(daemon.config.fan.follow_app, "the next app launch still follows")
        disconnect(app, from: daemon)
        XCTAssertEqual(modes(backend), [0, 0], "the connection ending afterwards changes nothing")
    }

    func testTwoAppsHandBackOnlyWhenTheLastOneLeaves() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.setFanLease(.hold, owner: otherApp)
        try daemon.upsertFanCurve(flat, activate: true)

        disconnect(app, from: daemon)
        XCTAssertEqual(modes(backend), [1, 1], "another session's app still holds it")
        XCTAssertEqual(daemon.telemetry(leaseOwner: otherApp).fanLease?.holders, 1)

        disconnect(otherApp, from: daemon)
        XCTAssertEqual(modes(backend), [0, 0])
    }

    func testTheSameAppTakingTheLeaseTwiceCountsOnce() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        XCTAssertEqual(daemon.telemetry().fanLease?.holders, 1)

        disconnect(app, from: daemon)
        XCTAssertEqual(modes(backend), [0, 0])
    }

    func testManualTargetsAreHandedBackToo() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.setFanManual(index: 1, rpm: 3000, force: false)
        XCTAssertEqual(backend.values["F1Md"], [1])

        disconnect(app, from: daemon)

        XCTAssertEqual(modes(backend), [0, 0])
        XCTAssertTrue(daemon.manualFanTargets.isEmpty)
    }

    // MARK: Without a lease

    func testWithoutAnyLeaseCurvesKeepRunningLikeBefore() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)

        disconnect(cli, from: daemon)

        XCTAssertEqual(modes(backend), [1, 1], "a CLI-only setup never follows an app")
        XCTAssertFalse(daemon.config.fan.follow_app)
        XCTAssertNil(daemon.telemetry().fanLease?.pausedProfile)
        XCTAssertFalse(try String(contentsOfFile: configPath, encoding: .utf8).contains("follow_app"),
                       "nothing new in a CLI user's config")
    }

    func testKeepRunningLetsCurvesOutliveTheApp() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)

        try daemon.setFanLease(.keepRunning, owner: app)
        disconnect(app, from: daemon)

        XCTAssertEqual(modes(backend), [1, 1])
        XCTAssertFalse(reloadedConfig().fan.follow_app, "saved for the next start")
    }

    func testKeepRunningResumesAPausedCurve() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        disconnect(app, from: daemon)

        try daemon.setFanLease(.keepRunning, owner: UUID())

        XCTAssertEqual(modes(backend), [1, 1])
    }

    // MARK: Other clients while the lease is held

    func testAProfileChangedOverSSHFollowsTheLeaseToo() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: false)
        try daemon.setFanProfile("performance")

        try daemon.setFanProfile("flat")  // from the CLI, which holds no lease
        XCTAssertEqual(modes(backend), [1, 1])

        disconnect(app, from: daemon)
        XCTAssertEqual(modes(backend), [0, 0])
        XCTAssertEqual(reloadedConfig().fan.profile, "flat", "the CLI's choice is the one saved")
    }

    func testACommandWhilePausedAppliesAtOnce() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        disconnect(app, from: daemon)

        try daemon.setFanProfile("flat")  // over SSH, Pulse closed

        XCTAssertEqual(modes(backend), [1, 1], "an explicit command is obeyed")
        XCTAssertNil(daemon.telemetry().fanLease?.pausedProfile)
    }

    func testDeletingThePausedProfileSavesAuto() throws {
        let (_, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        disconnect(app, from: daemon)

        try daemon.deleteFanCurve(named: "flat")

        XCTAssertEqual(reloadedConfig().fan.profile, "auto")
        try daemon.setFanLease(.hold, owner: UUID())
        XCTAssertEqual(daemon.telemetry().profile, "auto")
    }

    func testAStressTestCutShortByQuittingStillHandsTheFansBack() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        // The stress test switches to the curve under test, then the app dies
        // before it can restore the previous one.
        try daemon.setFanProfile("performance")
        backend.setTemperature(95)
        daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(modes(backend), [1, 1])

        disconnect(app, from: daemon)

        XCTAssertEqual(modes(backend), [0, 0])
    }

    // MARK: follow_app from the CLI

    func testFollowAppOnPausesACurveTheCLIStarted() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)
        XCTAssertEqual(modes(backend), [1, 1])

        try daemon.setFanLease(.followApp, owner: cli)

        XCTAssertEqual(modes(backend), [0, 0], "no app holds the lease")
        XCTAssertTrue(reloadedConfig().fan.follow_app)
        XCTAssertEqual(daemon.telemetry().fanLease?.pausedProfile, "flat")
        XCTAssertEqual(daemon.telemetry().fanLease?.holders, 0, "the CLI takes no lease")
    }

    func testFollowAppOffFromTheCLIEndsTheStickyPause() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        disconnect(app, from: daemon)  // the app was trashed

        try daemon.setFanLease(.keepRunning, owner: cli)

        XCTAssertEqual(modes(backend), [1, 1])
        let restarted = makeDaemon(celsius: 70, backend: backend)
        restarted.daemon.queue.sync { restarted.daemon.reconcileFanStartupLocked() }
        XCTAssertEqual(modes(backend), [1, 1], "and the curve survives a restart")
    }

    // MARK: Stress test cut short

    func testAStressTestKilledWithTheAppPutsTheReplacedProfileBack() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanProfile("performance", temporaryFor: app)
        XCTAssertTrue(try String(contentsOfFile: configPath, encoding: .utf8).contains("restore_profile = \"flat\""),
                      "saved in case the daemon dies too")

        disconnect(app, from: daemon)

        XCTAssertEqual(modes(backend), [0, 0])
        let config = reloadedConfig()
        XCTAssertEqual(config.fan.profile, "flat", "not the profile under test")
        XCTAssertNil(config.fan.restore_profile)
        try daemon.setFanLease(.hold, owner: UUID())
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2950, accuracy: 0.5, "Flat resumes, not Performance")
    }

    func testAStressTestThatFinishesForgetsTheReplacedProfile() throws {
        let (_, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanProfile("performance", temporaryFor: app)
        try daemon.setFanProfile("silent", temporaryFor: app)
        XCTAssertEqual(daemon.temporaryProfile?.previous, "flat", "a second profile under test keeps the original")
        try daemon.setFanProfile("flat")  // the run restores it

        disconnect(app, from: daemon)

        XCTAssertEqual(reloadedConfig().fan.profile, "flat")
        XCTAssertNil(daemon.temporaryProfile)
        XCTAssertNil(reloadedConfig().fan.restore_profile)
    }

    func testAKilledCLIStressTestPutsTheCurveBackAndKeepsItRunning() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanProfile("performance", temporaryFor: cli)

        disconnect(cli, from: daemon)

        XCTAssertEqual(daemon.config.fan.profile, "flat")
        XCTAssertEqual(modes(backend), [1, 1], "no lease involved: the curve runs on")
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2950, accuracy: 0.5)
    }

    func testADaemonRestartedMidStressTestStartsOnTheReplacedProfile() throws {
        let first = makeDaemon(celsius: 70)
        try first.daemon.upsertFanCurve(flat, activate: true)
        try first.daemon.setFanProfile("performance", temporaryFor: cli)

        let restarted = makeDaemon(celsius: 70, backend: first.backend)

        XCTAssertEqual(restarted.daemon.config.fan.profile, "flat")
        XCTAssertNil(reloadedConfig().fan.restore_profile)
        XCTAssertEqual(reloadedConfig().fan.profile, "flat")
    }

    func testAReplacedProfileDeletedMeanwhileFallsBackToAuto() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanProfile("performance", temporaryFor: cli)
        try daemon.deleteFanCurve(named: "flat")

        disconnect(cli, from: daemon)

        XCTAssertEqual(reloadedConfig().fan.profile, "auto")
        XCTAssertEqual(modes(backend), [0, 0])
    }

    func testChoosingAutoForgetsTheStressTest() throws {
        let (_, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanProfile("performance", temporaryFor: cli)
        try daemon.setFanAuto(index: nil)

        disconnect(cli, from: daemon)

        XCTAssertEqual(reloadedConfig().fan.profile, "auto")
    }

    // MARK: The end of a test puts back what it replaced

    func testAStressTestOfAPausedProfileLeavesItSavedAndPaused() throws {
        let (backend, daemon) = try makePausedDaemon()

        try daemon.setFanProfile("performance", temporaryFor: cli)
        XCTAssertEqual(modes(backend), [1, 1])
        try daemon.endTemporaryProfile(owner: cli, fallback: "flat")

        try assertPausedFlat(backend, daemon)
    }

    func testAKilledStressTestOfAPausedProfileLeavesItPausedToo() throws {
        let (backend, daemon) = try makePausedDaemon()
        try daemon.setFanProfile("performance", temporaryFor: cli)

        disconnect(cli, from: daemon)

        try assertPausedFlat(backend, daemon)
    }

    func testAFanTestOfAPausedProfileLeavesItSavedAndPaused() throws {
        let (backend, daemon) = try makePausedDaemon()

        for fan in 0..<2 { try daemon.setFanManual(index: fan, rpm: 2500, force: false, temporaryFor: cli) }
        XCTAssertEqual(modes(backend), [1, 1])
        try daemon.endTemporaryProfile(owner: cli, fallback: "flat")

        try assertPausedFlat(backend, daemon)
    }

    func testAKilledFanTestPutsTheCurveBack() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanManual(index: 0, rpm: 1500, force: false, temporaryFor: cli)

        disconnect(cli, from: daemon)

        XCTAssertEqual(daemon.telemetry().profile, "flat")
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2950, accuracy: 0.5)
    }

    func testAnAppOpenedDuringTheTestRunsThePausedCurve() throws {
        let (backend, daemon) = try makePausedDaemon()
        try daemon.setFanProfile("performance", temporaryFor: cli)
        try daemon.setFanLease(.hold, owner: app)

        try daemon.endTemporaryProfile(owner: cli, fallback: "flat")

        XCTAssertEqual(daemon.telemetry().profile, "flat")
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2950, accuracy: 0.5)
    }

    func testAStressTestPutsManualSpeedsBack() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanManual(index: 0, rpm: 2000, force: false)
        try daemon.setFanAuto(index: 1)
        XCTAssertEqual(modes(backend), [1, 0])
        try daemon.setFanProfile("performance", temporaryFor: cli)
        try daemon.setFanProfile("silent", temporaryFor: cli)

        try daemon.endTemporaryProfile(owner: cli, fallback: "manual")

        XCTAssertEqual(daemon.telemetry().profile, "manual")
        XCTAssertEqual(modes(backend), [1, 0], "only the fan held by hand")
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2000, accuracy: 0.5)
        XCTAssertEqual(reloadedConfig().fan.profile, "flat", "the saved profile is untouched")
    }

    func testAnotherChoiceDuringTheTestFallsBackToTheName() throws {
        let (_, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanProfile("performance", temporaryFor: cli)
        try daemon.setFanProfile("silent")

        try daemon.endTemporaryProfile(owner: cli, fallback: "flat")

        XCTAssertEqual(daemon.config.fan.profile, "flat")
    }

    func testTheEndOfATestDuringASafetyTripSaysSo() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.upsertFanCurve(flat, activate: true)
        try daemon.setFanProfile("performance", temporaryFor: cli)
        backend.setTemperature(115)
        for _ in 0..<2 { daemon.evaluateFanSubsystemLocked() }
        XCTAssertTrue(daemon.safetyGuard.isLatched)

        XCTAssertThrowsError(try daemon.endTemporaryProfile(owner: cli, fallback: "flat"))

        XCTAssertEqual(modes(backend), [0, 0])
        XCTAssertEqual(daemon.config.fan.restore_profile, "flat", "comes back once cool")
    }

    /// "flat" saved, the app closed: macOS runs the fans.
    private func makePausedDaemon() throws -> (backend: PulseFakeSMC, daemon: PulseDaemon) {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        disconnect(app, from: daemon)
        XCTAssertEqual(daemon.telemetry().fanLease?.pausedProfile, "flat")
        XCTAssertEqual(daemon.telemetry().chosenProfile, "flat")
        return (backend, daemon)
    }

    private func assertPausedFlat(_ backend: PulseFakeSMC, _ daemon: PulseDaemon, line: UInt = #line) throws {
        for _ in 0..<3 { daemon.evaluateFanSubsystemLocked() }
        XCTAssertEqual(modes(backend), [0, 0], "macOS runs the fans", line: line)
        XCTAssertEqual(daemon.telemetry().fanLease?.pausedProfile, "flat", line: line)
        XCTAssertNil(daemon.temporaryProfile, line: line)
        let saved = DaemonConfig.load(path: configPath).config.fan
        XCTAssertEqual(saved.profile, "flat", line: line)
        XCTAssertNil(saved.restore_profile, line: line)
        try daemon.setFanLease(.hold, owner: UUID())
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2950, accuracy: 0.5, "the app resumes it", line: line)
    }

    // MARK: Safety guard

    func testTheSafetyGuardStaysQuietWhileTheCurveIsPaused() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)
        disconnect(app, from: daemon)

        backend.setTemperature(130)
        backend.writes.removeAll()
        for _ in 0..<5 { daemon.evaluateFanSubsystemLocked() }

        XCTAssertEqual(modes(backend), [0, 0], "macOS already runs the fans")
        XCTAssertTrue(backend.writes.isEmpty, "\(backend.writes)")
        XCTAssertEqual(reloadedConfig().fan.profile, "flat", "nothing to trip, so nothing to reset")
    }

    func testATripWhileTheAppIsOpenStillResetsTheProfile() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)

        backend.setTemperature(130)
        for _ in 0..<5 { daemon.evaluateFanSubsystemLocked() }

        XCTAssertEqual(modes(backend), [0, 0])
        XCTAssertEqual(daemon.config.fan.profile, "auto")
        disconnect(app, from: daemon)
        XCTAssertEqual(modes(backend), [0, 0])
    }

    // MARK: Daemon restarts

    /// kill -9 of the daemon leaves the fans where they were; launchd starts a
    /// new one, which must not drive them again until the app is back.
    func testARestartedDaemonWaitsForTheAppAndHandsLeftoverFansBack() throws {
        let first = makeDaemon(celsius: 70)
        try first.daemon.setFanLease(.hold, owner: app)
        try first.daemon.upsertFanCurve(flat, activate: true)
        XCTAssertEqual(modes(first.backend), [1, 1])

        let restarted = makeDaemon(celsius: 70, backend: first.backend)
        restarted.daemon.queue.sync { restarted.daemon.reconcileFanStartupLocked() }

        XCTAssertEqual(modes(first.backend), [0, 0], "leftover manual mode handed back at start")
        XCTAssertEqual(restarted.daemon.telemetry().fanLease?.pausedProfile, "flat")
        restarted.daemon.evaluateFanSubsystemLocked()
        XCTAssertEqual(modes(first.backend), [0, 0], "and kept there")

        try restarted.daemon.setFanLease(.hold, owner: UUID())
        XCTAssertEqual(modes(first.backend), [1, 1], "the app reconnects: the curve resumes")
    }

    func testARestartedDaemonWithoutTheAppKeepsRunningCLICurves() throws {
        let first = makeDaemon(celsius: 70)
        try first.daemon.upsertFanCurve(flat, activate: true)

        let restarted = makeDaemon(celsius: 70, backend: first.backend)
        restarted.daemon.queue.sync { restarted.daemon.reconcileFanStartupLocked() }

        XCTAssertEqual(modes(first.backend), [1, 1])
        XCTAssertNil(restarted.daemon.telemetry().fanLease?.pausedProfile)
    }

    func testTerminationHandsEveryFanBackAndKeepsTheProfile() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)

        daemon.restoreHardwareDefaultsBestEffort()  // SIGTERM: upgrade, bootout, shutdown

        XCTAssertEqual(modes(backend), [0, 0])
        XCTAssertEqual(reloadedConfig().fan.profile, "flat")
    }

    /// `pulse service uninstall` sets every fan to auto through the daemon, then
    /// boots it out (SIGTERM).
    func testUninstallHandsEveryFanBack() throws {
        let (backend, daemon) = makeDaemon(celsius: 70)
        try daemon.setFanLease(.hold, owner: app)
        try daemon.upsertFanCurve(flat, activate: true)

        try daemon.setFanAuto(index: nil)
        daemon.restoreHardwareDefaultsBestEffort()

        XCTAssertEqual(modes(backend), [0, 0])
        XCTAssertEqual(reloadedConfig().fan.profile, "auto", "a reinstall starts with macOS in charge")
    }

    // MARK: Config and wire format

    func testFollowAppRoundTripsAndOlderFilesDefaultToOff() throws {
        let (_, daemon) = makeDaemon()
        try daemon.setFanLease(.hold, owner: app)
        XCTAssertTrue(try String(contentsOfFile: configPath, encoding: .utf8).contains("follow_app = true"))
        XCTAssertTrue(reloadedConfig().fan.follow_app)

        try "[fan]\nprofile = \"balanced\"\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        XCTAssertFalse(reloadedConfig().fan.follow_app)
    }

    func testTakingTheLeaseNeverRewritesAConfigThatFailsToParse() throws {
        try "[fan\nprofile = ".write(toFile: configPath, atomically: true, encoding: .utf8)
        let (_, daemon) = makeDaemon()
        XCTAssertNotNil(daemon.configError)

        try daemon.setFanLease(.hold, owner: app)

        XCTAssertEqual(try String(contentsOfFile: configPath, encoding: .utf8), "[fan\nprofile = ")
    }

    func testTelemetryFromAnOlderDaemonHasNoLease() throws {
        let telemetry = TelemetryDTO(
            timestamp: Date(timeIntervalSince1970: 1_800_000_000), daemonVersion: "0.2.4", profile: "auto", temperatures: [], fans: [], curve: [], power: [],
            safety: SafetyStateDTO(latched: false, ceilingCelsius: 100, lastTripReason: nil), lastError: nil
        )
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: PulseXPCCoding.encode(telemetry)) as? [String: Any])
        json.removeValue(forKey: "fanLease")
        let decoded = try PulseXPCCoding.decode(TelemetryDTO.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.fanLease)

        var current = telemetry
        current.fanLease = FanLeaseDTO(held: true, followsApp: true, holders: 2, pausedProfile: nil)
        XCTAssertEqual(try PulseXPCCoding.decode(TelemetryDTO.self, from: PulseXPCCoding.encode(current)), current)
        XCTAssertEqual(try PulseXPCCoding.decode(FanLeaseRequestDTO.self, from: Data(#"{"action":"keepRunning"}"#.utf8)).action, .keepRunning)
    }

    // MARK: Helpers

    private let flat = FanCurveSpec(name: "flat", points: [FanCurveSpecPoint(50, .percent(0)), FanCurveSpecPoint(90, .percent(100))])

    private func disconnect(_ owner: UUID, from daemon: PulseDaemon) {
        daemon.fanLeaseConnectionEnded(owner: owner)
        daemon.queue.sync {}
    }

    private func modes(_ backend: PulseFakeSMC) -> [UInt8] {
        ["F0Md", "F1Md"].map { backend.values[$0]?.first ?? 255 }
    }

    /// What a new daemon starts with (it may apply `restore_profile` and save).
    private func reloadedConfig() -> DaemonConfig {
        makeDaemon().daemon.config
    }

    /// Two fans (1000–4900 RPM) and, when `celsius` is given, one readable `Tp01`
    /// sensor. Pass `backend` to start a new daemon on the same hardware.
    private func makeDaemon(celsius: Double? = nil, backend existing: PulseFakeSMC? = nil) -> (backend: PulseFakeSMC, daemon: PulseDaemon) {
        let backend = existing ?? PulseFakeSMC()
        if existing == nil {
            for fan in 0..<2 {
                backend.values["F\(fan)Md"] = [0]
                backend.values["F\(fan)Tg"] = FanController.float32LittleEndianBytes(0)
                backend.values["F\(fan)Mn"] = FanController.float32LittleEndianBytes(1000)
                backend.values["F\(fan)Mx"] = FanController.float32LittleEndianBytes(4900)
            }
            if let celsius { backend.setTemperature(celsius) }
        }
        let daemon = PulseDaemon(
            backend: backend,
            reader: celsius == nil ? nil : SensorReader(backend: backend),
            capabilities: Capabilities(
                fans: (0..<2).map {
                    FanCapability(index: $0, actualKey: "F\($0)Ac", targetKey: "F\($0)Tg", minimumKey: "F\($0)Mn",
                                  maximumKey: "F\($0)Mx", modeKey: "F\($0)Md")
                },
                ftstAvailable: false
            ),
            configPath: configPath
        )
        return (backend, daemon)
    }
}
