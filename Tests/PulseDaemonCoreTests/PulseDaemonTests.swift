import Foundation
import Darwin
import XCTest
@testable import PulseDaemonCore
@testable import SMCCore
import PolicyEngine
import ProductIdentity
import PulseProtocol

final class PulseDaemonTests: XCTestCase {
    private var configPath: String!

    override func setUp() {
        super.setUp()
        setenv("\(ProductIdentity.environmentPrefix)_SENTRY_DISABLED", "1", 1)
        configPath = NSTemporaryDirectory() + "pulse-test-\(UUID().uuidString).toml"
    }

    override func tearDown() {
        if let configPath {
            try? FileManager.default.removeItem(atPath: configPath)
        }
        unsetenv("\(ProductIdentity.environmentPrefix)_SENTRY_DISABLED")
        super.tearDown()
    }

    // MARK: - Fan safety guard at the integration layer

    func testFanGuardForcesAutoWhenSensorsUnreadable() throws {
        // Regression for the fail-open found in review: manual fans + zero readable
        // temperature sensors must hand control back to the system, at the daemon level.
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)

        try daemon.setFanManual(index: 0, rpm: 2000, force: false)
        XCTAssertTrue(daemon.ftstGate.hasManualFans)
        backend.writes.removeAll()

        daemon.evaluateFanSubsystemLocked()

        XCTAssertTrue(daemon.safetyGuard.isLatched, "blind guard must latch")
        XCTAssertTrue(
            backend.writes.contains { $0.key == "F0Md" && $0.bytes == [0] },
            "fans must be restored to auto; writes: \(backend.writes)"
        )
        XCTAssertEqual(daemon.config.fan.profile, "auto")
        XCTAssertNil(daemon.config.fan.restore_profile, "manual targets are runtime-only: nothing to set aside")
        XCTAssertFalse(daemon.ftstGate.hasManualFans)
    }

    func testFailedSafetyHandBackIsRetriedUntilTheFanGoesBack() throws {
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)
        try daemon.setFanManual(index: 0, rpm: 2000, force: false)
        let hot = [FanTemperatureSample(sensor: "TC0P", celsius: 105)]

        backend.failingWriteKeys = ["F0Md"]
        daemon.evaluateFanSubsystemLocked(samples: hot)
        daemon.evaluateFanSubsystemLocked(samples: hot)

        XCTAssertTrue(daemon.safetyGuard.isLatched)
        XCTAssertEqual(daemon.pendingFanRestores, [0], "a fan that refused auto must stay tracked")
        XCTAssertEqual(backend.values["F0Md"], [1])

        backend.failingWriteKeys = []
        daemon.evaluateFanSubsystemLocked(samples: hot)

        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertTrue(daemon.pendingFanRestores.isEmpty)
    }

    func testLatchedGuardRejectsManualControl() throws {
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)

        try daemon.setFanManual(index: 0, rpm: 2000, force: false)
        daemon.evaluateFanSubsystemLocked()  // trips (no sensors) and latches

        XCTAssertThrowsError(try daemon.setFanManual(index: 0, rpm: 2000, force: false)) { error in
            XCTAssertTrue("\(error)".contains("safety guard"), "unexpected error: \(error)")
            XCTAssertTrue("\(error)".contains("(95C, Tp* hot spots 105C)"), "real release thresholds: \(error)")
        }
    }

    // MARK: - Startup reconciliation

    func testFailedManualRestoreRemainsTrackedAndRetries() throws {
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)
        backend.failingWriteKeys = ["F0Tg"]
        backend.failingAutoWrites = 1

        XCTAssertThrowsError(try daemon.setFanManual(index: 0, rpm: 2000, force: false))
        XCTAssertEqual(backend.values["F0Md"], [1])
        XCTAssertTrue(daemon.ftstGate.hasManualFans)

        XCTAssertThrowsError(try daemon.setFanManual(index: 0, rpm: 2500, force: false))
        daemon.evaluateFanSubsystemLocked()

        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertFalse(daemon.ftstGate.hasManualFans)
    }

    func testStartupReconciliationRestoresCrashResidue() {
        // SMC reports a fan stuck in manual mode but the daemon has no local policy:
        // startup must restore auto.
        let backend = RecordingBackend()
        backend.values["F0Md"] = [1]
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)
        backend.writes.removeAll()

        daemon.reconcileFanStartupLocked()

        XCTAssertTrue(
            backend.writes.contains { $0.key == "F0Md" && $0.bytes == [0] },
            "leftover manual mode must be restored to auto; writes: \(backend.writes)"
        )
    }

    // MARK: - Charge policy through the daemon glue

    func testChargeEvaluationDisablesChargingAboveLimit() throws {
        let backend = RecordingBackend()
        backend.values["BUIC"] = [85]          // charge percent (ui8)
        backend.values["CH0B"] = [0]           // charging allowed
        backend.values["CH0C"] = [0]
        backend.values["AC-W"] = [1]           // plugged in
        let daemon = makeDaemon(backend: backend, capabilities: .oneFanWithCharging)

        try daemon.setChargeLimit("70-80")     // 85% > upper bound 80 while charging allowed

        XCTAssertTrue(
            backend.writes.contains { $0.key == "CH0B" && $0.bytes == [2] },
            "charging must be disabled above the limit; writes: \(backend.writes)"
        )
    }

    func testNoChargingControlKeysLeavesChargingToMacOSWithoutErrors() throws {
        // M1 Pro on macOS 27: battery readable, no CH0B/CHTE. With no limit set the
        // policy must neither write nor report an error every period.
        let backend = RecordingBackend()
        backend.values["BUIC"] = [80]
        backend.values["AC-W"] = [1]
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)

        try daemon.setChargeLimit("100")

        XCTAssertFalse(backend.writes.contains { $0.key.hasPrefix("CH") }, "writes: \(backend.writes)")
        XCTAssertNil(daemon.daemonStatus().lastError)
    }

    func testDesktopMacWithoutBatteryHasNoDaemonError() {
        // Mac mini: no BUIC at all. The 10 s battery evaluation must not leave
        // an error behind (pulse doctor reported it as a fault).
        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)
        daemon.evaluateBatteryLocked()
        XCTAssertNil(daemon.daemonStatus().lastError)
    }

    func testChargeLimitWithoutChargingControlKeysIsReportedNotWritten() throws {
        let backend = RecordingBackend()
        backend.values["BUIC"] = [80]
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)

        try daemon.setChargeLimit("80")

        XCTAssertFalse(backend.writes.contains { $0.key.hasPrefix("CH") })
        XCTAssertTrue(daemon.daemonStatus().lastError?.contains("no charging control keys") ?? false)
    }

    // MARK: - Below-minimum gating

    func testForegroundDischargeStopsAtTargetAndReassertsFirmwareReset() throws {
        let (backend, daemon) = makeAdapterDaemon()
        let owner = UUID()
        let now: TimeInterval = 100
        try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: owner, now: now)
        XCTAssertEqual(backend.values["CHIE"], [1])

        backend.values["CHIE"] = [0]
        daemon.evaluateForegroundDischargeLocked(now: now + 1)
        XCTAssertEqual(backend.values["CHIE"], [1])

        backend.values["BUIC"] = [40]
        daemon.evaluateForegroundDischargeLocked(now: now + 2)
        XCTAssertEqual(backend.values["CHIE"], [0])
        daemon.evaluateForegroundDischargeLocked(now: now + 3)
        XCTAssertEqual(backend.values["CHIE"], [0])
    }

    func testForegroundDischargeLeaseRequiresLiveOwnerAndRenewal() throws {
        let (backend, daemon) = makeAdapterDaemon()
        let owner = UUID()
        let now: TimeInterval = 100
        try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: owner, now: now)
        XCTAssertThrowsError(try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: UUID(), now: now))
        daemon.cancelForegroundDischarge(owner: UUID())
        _ = daemon.daemonStatus()
        XCTAssertEqual(backend.values["CHIE"], [1])

        try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: owner, now: now + 20)
        daemon.evaluateForegroundDischargeLocked(now: now + 31)
        XCTAssertEqual(backend.values["CHIE"], [1])
        daemon.evaluateForegroundDischargeLocked(now: now + 51)
        XCTAssertEqual(backend.values["CHIE"], [0])
    }

    func testForegroundDischargeRetriesFailedDisconnectRestore() throws {
        let (backend, daemon) = makeAdapterDaemon()
        let owner = UUID()
        try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: owner)
        backend.failingWriteKeys = ["CHIE"]

        daemon.cancelForegroundDischarge(owner: owner)
        _ = daemon.daemonStatus()
        XCTAssertEqual(backend.values["CHIE"], [1])
        XCTAssertThrowsError(try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: UUID()))

        backend.failingWriteKeys = []
        daemon.tickLocked()
        XCTAssertEqual(backend.values["CHIE"], [0])
        try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: UUID())
        XCTAssertEqual(backend.values["CHIE"], [1])
    }

    func testCompletedOwnersDisconnectDoesNotStopTheNextDischarge() throws {
        let (backend, daemon) = makeAdapterDaemon()
        let firstOwner = UUID()
        let secondOwner = UUID()
        try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: firstOwner)
        backend.values["BUIC"] = [40]
        daemon.tickLocked()
        XCTAssertEqual(backend.values["CHIE"], [0])

        try daemon.setAdapterEnabled(false, dischargeTarget: 30, owner: secondOwner)
        daemon.cancelForegroundDischarge(owner: firstOwner)
        _ = daemon.daemonStatus()
        XCTAssertEqual(backend.values["CHIE"], [1])

        daemon.cancelForegroundDischarge(owner: secondOwner)
        _ = daemon.daemonStatus()
        XCTAssertEqual(backend.values["CHIE"], [0])
    }

    func testForegroundDischargeRestoresAfterUnreadableBatteryAndPartialCutFailure() throws {
        let (backend, daemon) = makeAdapterDaemon()
        backend.adapterCutFailuresAfterWrite = 3
        XCTAssertThrowsError(try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: UUID()))
        XCTAssertEqual(backend.values["CHIE"], [0])

        try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: UUID())
        backend.values.removeValue(forKey: "BUIC")
        daemon.tickLocked()
        XCTAssertEqual(backend.values["CHIE"], [0])
    }

    func testStartupRestoresOrphanAdapterCutButPreservesForceDischarge() throws {
        let (backend, daemon) = makeAdapterDaemon()
        backend.values["CHIE"] = [1]
        daemon.reconcileAdapterStartupLocked()
        XCTAssertEqual(backend.values["CHIE"], [0])

        try daemon.setChargeLimit("70-80", forceDischarge: true)
        XCTAssertEqual(backend.values["CHIE"], [1])
        daemon.reconcileAdapterStartupLocked()
        XCTAssertEqual(backend.values["CHIE"], [1])
        XCTAssertThrowsError(try daemon.setAdapterEnabled(false, dischargeTarget: 40, owner: UUID()))
    }

    func testForegroundDischargeRejectsInvalidRequestsBeforeWriting() throws {
        let (backend, daemon) = makeAdapterDaemon()
        for target in [-1, 101] {
            XCTAssertThrowsError(try daemon.setAdapterEnabled(false, dischargeTarget: target, owner: UUID()))
        }
        XCTAssertThrowsError(try daemon.setAdapterEnabled(true, dischargeTarget: 40, owner: UUID()))
        XCTAssertThrowsError(try daemon.setAdapterEnabled(false, dischargeTarget: 40))
        XCTAssertEqual(backend.values["CHIE"], [0])
        XCTAssertEqual(daemon.batteryStatus().foregroundDischargeSupported, true)
    }

    func testXPCDisconnectRestoresForegroundDischarge() throws {
        let (backend, daemon) = makeAdapterDaemon()
        let listener = NSXPCListener.anonymous()
        let delegate = ListenerDelegate(daemon: daemon)
        listener.delegate = delegate
        listener.resume()
        defer { listener.invalidate() }
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: PulseDaemonXPCProtocol.self)
        connection.resume()
        let started = expectation(description: "discharge started through XPC")
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { error in
            XCTFail("XPC failed: \(error)")
            started.fulfill()
        } as? PulseDaemonXPCProtocol)
        let request = try PulseXPCCoding.encode(SetEnabledRequestDTO(enabled: false, dischargeTarget: 40))
        proxy.setAdapterEnabled(request) { _, error in
            XCTAssertNil(error)
            started.fulfill()
        }
        wait(for: [started], timeout: 5)
        XCTAssertEqual(backend.values["CHIE"], [1])

        connection.invalidate()
        let deadline = Date().addingTimeInterval(5)
        while backend.values["CHIE"] != [0], Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(backend.values["CHIE"], [0])
    }

    func testBelowMinimumIsClampedWithoutForce() throws {
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)

        try daemon.setFanManual(index: 0, rpm: 200, force: false)

        XCTAssertTrue(
            backend.writes.contains { $0.key == "F0Tg" && $0.bytes == FanController.float32LittleEndianBytes(1000) },
            "below-minimum target must clamp to the fan minimum; writes: \(backend.writes)"
        )
    }

    func testForceAloneCannotGoBelowMinimum() {
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)

        XCTAssertThrowsError(try daemon.setFanManual(index: 0, rpm: 200, force: true)) { error in
            XCTAssertTrue("\(error)".contains("allow_below_minimum"), "error must point at the config opt-in: \(error)")
        }
        XCTAssertFalse(
            backend.writes.contains { $0.key == "F0Tg" && $0.bytes == FanController.float32LittleEndianBytes(200) },
            "no below-minimum write may reach the SMC without the opt-in"
        )
    }

    func testForceWithConfigOptInAllowsBelowMinimumButNeverAboveMaximum() throws {
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)
        daemon.config.safety.allow_below_minimum = true

        try daemon.setFanManual(index: 0, rpm: 0, force: true)
        XCTAssertTrue(
            backend.writes.contains { $0.key == "F0Tg" && $0.bytes == FanController.float32LittleEndianBytes(0) },
            "opt-in plus --force must allow a full fan stop; writes: \(backend.writes)"
        )

        try daemon.setFanManual(index: 0, rpm: 9000, force: true)
        XCTAssertTrue(
            backend.writes.contains { $0.key == "F0Tg" && $0.bytes == FanController.float32LittleEndianBytes(4900) },
            "the reported maximum is a hard ceiling even with --force; writes: \(backend.writes)"
        )
    }

    // MARK: - Config persistence

    func testConfigRoundtripAcrossDaemonInstances() throws {
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)
        try daemon.setChargeLimit("70-80")

        let reloaded = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)
        XCTAssertEqual(reloaded.config.battery.limit, "70-80")
    }

    func testForceDischargeRoundtripsAndStopsWithDisabledLimit() throws {
        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)
        try daemon.setChargeLimit("70-80", forceDischarge: true)

        let reloaded = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)
        XCTAssertEqual(reloaded.config.battery.limit, "70-80")
        XCTAssertTrue(reloaded.config.battery.force_discharge, "writeConfig must persist battery.force_discharge")

        try reloaded.setChargeLimit("100", forceDischarge: true)

        let stopped = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)
        XCTAssertEqual(stopped.config.battery.limit, "100")
        XCTAssertFalse(stopped.config.battery.force_discharge, "disabled charge limiting cannot keep force-discharge armed")
    }

    /// Configs written by Pulse 1.x carry a `[sentry]` section: it is ignored,
    /// never a parse error, and dropped at the next save.
    func testLegacySentrySectionIsIgnored() throws {
        try """
        [battery]
        limit = "80"

        [sentry]
        dsn = "https://public@example.invalid/1"
        environment = "staging"
        debug = true
        traces_sample_rate = 0.5
        """.write(toFile: configPath, atomically: true, encoding: .utf8)

        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)
        XCTAssertNil(daemon.configError)
        XCTAssertEqual(daemon.config.battery.limit, "80")
        try daemon.setChargeLimit("70-80")
        let text = try String(contentsOfFile: configPath, encoding: .utf8)
        XCTAssertFalse(text.contains("[sentry]"))
    }

    /// Configs written by Pulse 1.x may carry smctl's `[[alert]]` tables: they are
    /// ignored, never a parse error, and dropped at the next save.
    func testLegacyAlertTablesAreIgnored() throws {
        try """
        [battery]
        limit = "80"

        [[alert]]
        name = "cpu-hot"
        on = "temp"
        sensor = "Tp09"
        above = 85.0
        action = "exec"
        command = ["/usr/local/bin/notify.sh", "{name}", "{value}"]
        """.write(toFile: configPath, atomically: true, encoding: .utf8)

        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)
        XCTAssertNil(daemon.configError)
        XCTAssertEqual(daemon.config.battery.limit, "80")
        try daemon.setChargeLimit("70-80")
        let text = try String(contentsOfFile: configPath, encoding: .utf8)
        XCTAssertFalse(text.contains("[[alert]]"))
        XCTAssertNil(makeDaemon(backend: RecordingBackend(), capabilities: .oneFan).configError)
    }

    // MARK: - Config decoding tolerance (issue #9)

    func testDoubleConfigFieldsAcceptTomlIntegers() throws {
        // TOML keeps integers distinct from floats, so a natural `temp_ceiling = 95`
        // / `points = [[105, 2000]]` used to throw a type mismatch and silently reset
        // the ENTIRE config to defaults.
        try """
        [safety]
        temp_ceiling = 95

        [[fan.curves]]
        name = "test"
        sensors = []
        points = [[0, "max"], [105, 2000]]
        hysteresis = 3
        slew_rate = 600
        fall_slew_rate = 180
        """.write(toFile: configPath, atomically: true, encoding: .utf8)

        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)

        XCTAssertFalse(
            daemon.daemonStatus().lastError?.contains("failed to parse") ?? false,
            "a valid integer config must not be reported as a parse error"
        )
        XCTAssertEqual(daemon.config.safety.temp_ceiling, 95)
        let curve = try XCTUnwrap(daemon.config.fan.curves.first)
        XCTAssertEqual(curve.hysteresis, 3)
        XCTAssertEqual(curve.slew_rate, 600)
        XCTAssertEqual(curve.fall_slew_rate, 180)
        XCTAssertEqual(curve.points, [[.number(0), .maximum], [.number(105), .number(2000)]])
    }

    func testFanCurveWeightsAcceptIntegerValues() throws {
        // Integer weights are the natural way to write them and must not throw and
        // discard the whole config (gap caught in preflight review).
        try """
        [[fan.curves]]
        name = "test"
        sensors = ["Tp01", "Tg05"]
        points = [[0.0, "max"]]
        weights = { Tp01 = 2, Tg05 = 1 }
        """.write(toFile: configPath, atomically: true, encoding: .utf8)

        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)

        XCTAssertFalse(daemon.daemonStatus().lastError?.contains("failed to parse") ?? false)
        XCTAssertEqual(daemon.config.fan.curves.first?.weights, ["Tp01": 2, "Tg05": 1])
    }

    func testFanCurveWeightsAcceptMixedIntegerAndFloat() throws {
        try """
        [[fan.curves]]
        name = "test"
        sensors = ["Tp01", "Tg05"]
        points = [[0.0, "max"]]
        weights = { Tp01 = 2, Tg05 = 1.5 }
        """.write(toFile: configPath, atomically: true, encoding: .utf8)

        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)

        XCTAssertFalse(daemon.daemonStatus().lastError?.contains("failed to parse") ?? false)
        XCTAssertEqual(daemon.config.fan.curves.first?.weights, ["Tp01": 2, "Tg05": 1.5])
    }

    func testFanCurveOmittingHysteresisDefaultsToZero() throws {
        // `hysteresis` used to be required — omitting it threw keyNotFound and reset
        // the whole config.
        try """
        [[fan.curves]]
        name = "test"
        sensors = []
        points = [[0.0, "max"]]
        """.write(toFile: configPath, atomically: true, encoding: .utf8)

        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)

        XCTAssertFalse(daemon.daemonStatus().lastError?.contains("failed to parse") ?? false)
        XCTAssertEqual(daemon.config.fan.curves.first?.hysteresis, 0)
    }

    func testMalformedConfigSurfacesInDaemonStatusAndFallsBackToDefaults() throws {
        // Part 2: a genuine type error must be visible in `service status`, not
        // silently swallowed while the daemon runs on defaults.
        try """
        [safety]
        temp_ceiling = "boom"
        """.write(toFile: configPath, atomically: true, encoding: .utf8)

        let daemon = makeDaemon(backend: RecordingBackend(), capabilities: .oneFan)

        let status = daemon.daemonStatus()
        XCTAssertEqual(
            daemon.config.safety.temp_ceiling, FanSafetyGuard.defaultCeilingCelsius,
            "unparseable config must fall back to defaults, not crash"
        )
        let reported = try XCTUnwrap(status.lastError, "config parse failure must surface in status")
        XCTAssertTrue(reported.contains("failed to parse"), "status should explain the failure: \(reported)")
    }

    func testNanTomlCeilingStillRestoresOverheatedManualFan() throws {
        try "[safety]\ntemp_ceiling = nan\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        let backend = RecordingBackend()
        let daemon = makeDaemon(backend: backend, capabilities: .oneFan)
        XCTAssertTrue(daemon.config.safety.temp_ceiling.isNaN)
        try daemon.setFanManual(index: 0, rpm: 2000, force: false)
        let samples = [FanTemperatureSample(sensor: "TC0P", celsius: 105)]

        daemon.evaluateFanSubsystemLocked(samples: samples)
        daemon.evaluateFanSubsystemLocked(samples: samples)

        XCTAssertTrue(daemon.safetyGuard.isLatched)
        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertEqual(daemon.safetyGuard.configuredCeilingCelsius, 100)
    }

    // MARK: - Helpers

    private func makeAdapterDaemon() -> (RecordingBackend, PulseDaemon) {
        let backend = RecordingBackend()
        backend.values["BUIC"] = [85]
        backend.values["CH0B"] = [0]
        backend.values["CH0C"] = [0]
        backend.values["CHIE"] = [0]
        return (backend, makeDaemon(backend: backend, capabilities: .oneFanWithAdapter))
    }

    private func makeDaemon(backend: RecordingBackend, capabilities: Capabilities) -> PulseDaemon {
        // Seed the fan keys so mode/target writes pass the key-info size check.
        backend.values["F0Md"] = backend.values["F0Md"] ?? [0]
        backend.values["F0Tg"] = backend.values["F0Tg"] ?? FanController.float32LittleEndianBytes(0)
        backend.values["F0Mn"] = FanController.float32LittleEndianBytes(1000)
        backend.values["F0Mx"] = FanController.float32LittleEndianBytes(4900)
        return PulseDaemon(
            backend: backend,
            reader: nil,  // nil reader == zero readable temperature sensors
            capabilities: capabilities,
            configPath: configPath
        )
    }
}

final class XPCAuthorizationTests: XCTestCase {
    func testUserIsAdminHandlesSystemAccountsWithNegativeIDs() {
        // nobody is uid/gid -2 (4294967294 as uid_t). The group lookup must not
        // trap converting such ids to Int32 — a non-admin caller crashing the
        // daemon is a local DoS (regression test for a real crash).
        XCTAssertFalse(XPCService.userIsAdmin(uid_t(bitPattern: -2)))
    }

    func testUserIsAdminReturnsFalseForUnknownUID() {
        XCTAssertFalse(XPCService.userIsAdmin(54321))
    }
}

private extension Capabilities {
    static var oneFanWithAdapter: Capabilities {
        var capabilities = oneFanWithCharging
        capabilities.adapterControl = SMCControlKeyGroup(
            identifier: "CHIE", statusKey: "CHIE", requiredKeys: ["CHIE"],
            enableWrites: [SMCKeyWrite(key: "CHIE", bytes: [0])],
            disableWrites: [SMCKeyWrite(key: "CHIE", bytes: [1])]
        )
        return capabilities
    }

    static var oneFan: Capabilities {
        Capabilities(
            fans: [FanCapability(
                index: 0,
                actualKey: "F0Ac",
                targetKey: "F0Tg",
                minimumKey: "F0Mn",
                maximumKey: "F0Mx",
                modeKey: "F0Md"
            )],
            ftstAvailable: false
        )
    }

    static var oneFanWithCharging: Capabilities {
        var capabilities = Capabilities.oneFan
        capabilities.chargingControl = SMCControlKeyGroup(
            identifier: "CH0B+CH0C",
            statusKey: "CH0B",
            requiredKeys: ["CH0B", "CH0C"],
            enableWrites: [SMCKeyWrite(key: "CH0B", bytes: [0]), SMCKeyWrite(key: "CH0C", bytes: [0])],
            disableWrites: [SMCKeyWrite(key: "CH0B", bytes: [2]), SMCKeyWrite(key: "CH0C", bytes: [2])]
        )
        capabilities.batteryKeys = ["BUIC", "AC-W"]
        return capabilities
    }
}

/// Mock SMC backend: key/value store for reads, append log for writes.
/// Writes apply immediately (no async-settle simulation needed at this layer).
private final class RecordingBackend: SMCWriteBackend {
    private let lock = NSLock()
    private var storedValues: [String: [UInt8]] = [:]
    var values: [String: [UInt8]] {
        get { lock.withLock { storedValues } }
        set { lock.withLock { storedValues = newValue } }
    }
    var writes: [(key: String, bytes: [UInt8])] = []
    var failingWriteKeys: Set<String> = []
    var failingAutoWrites = 0
    var adapterCutFailuresAfterWrite = 0

    func readKeyInfo(_ key: String) throws -> SMCKeyInfo {
        guard let bytes = values[key] else {
            throw SMCError.notFound
        }
        let dataType: String
        switch bytes.count {
        case 1: dataType = "ui8 "
        case 4: dataType = "flt "   // fan keys (F0Tg/F0Mn/F0Mx) are 4-byte floats
        default: dataType = "hex_"
        }
        return SMCKeyInfo(
            dataSize: UInt32(bytes.count),
            dataType: FourCharCode.unchecked(dataType),
            dataAttributes: 0xC0
        )
    }

    func readValue(_ key: String) throws -> SMCReadValue {
        SMCReadValue(key: key, info: try readKeyInfo(key), bytes: values[key] ?? [])
    }

    func writeRawValue(_ key: String, bytes: [UInt8]) throws {
        if key.hasSuffix("Md"), bytes == [0], failingAutoWrites > 0 {
            failingAutoWrites -= 1
            throw SMCError.badCommand
        }
        if failingWriteKeys.contains(key) {
            throw SMCError.badCommand
        }
        writes.append((key, bytes))
        values[key] = bytes
        if key == "CHIE", bytes == [1], adapterCutFailuresAfterWrite > 0 {
            adapterCutFailuresAfterWrite -= 1
            throw SMCError.badCommand
        }
    }
}
