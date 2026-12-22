import Darwin
import Foundation
import XCTest
@testable import PulseDaemonCore
@testable import SMCCore
import PolicyEngine
import ProductIdentity
import PulseProtocol

/// The daemon's XPC surface over a real anonymous connection, with a fake SMC
/// and a temporary config. `removePulse` and `installCommandLineTool` are never
/// called: their paths are the real system ones and cannot be redirected.
final class XPCServiceTests: XCTestCase {
    private var configPath: String!
    private var backend: PulseFakeSMC!
    private var daemon: PulseDaemon!
    private var listener: NSXPCListener!
    private var delegate: ListenerDelegate!
    private var connections: [NSXPCConnection] = []

    override func setUp() {
        super.setUp()
        setenv("\(ProductIdentity.environmentPrefix)_SENTRY_DISABLED", "1", 1)
        configPath = NSTemporaryDirectory() + "pulse-xpc-test-\(UUID().uuidString).toml"
        backend = PulseFakeSMC()
        daemon = makeDaemon(backend: backend)
        listener = NSXPCListener.anonymous()
        delegate = ListenerDelegate(daemon: daemon)
        listener.delegate = delegate
        listener.resume()
    }

    override func tearDown() {
        connections.forEach { $0.invalidate() }
        connections = []
        listener.invalidate()
        // Let what the invalidations queued run before the config goes away.
        daemon.queue.sync {}
        if let configPath { try? FileManager.default.removeItem(atPath: configPath) }
        unsetenv("\(ProductIdentity.environmentPrefix)_SENTRY_DISABLED")
        super.tearDown()
    }

    // MARK: Reads

    func testPingAnswersWithTheProtocolVersion() throws {
        let proxy = try connect().proxy
        let ping = try value(PingDTO.self) { proxy.daemonPing(withReply: $0) }
        XCTAssertTrue(ping.ok)
        XCTAssertEqual(ping.version, PulseProtocolInfo.version)
    }

    func testTelemetryCarriesSensorsProfileAndThisConnectionsLease() throws {
        let proxy = try connect().proxy
        let telemetry = try value(TelemetryDTO.self) { proxy.getTelemetry(withReply: $0) }
        XCTAssertEqual(telemetry.profile, "auto")
        XCTAssertEqual(telemetry.temperatures.first { $0.key == "Tp01" }?.celsius ?? -1, 70, accuracy: 0.01)
        XCTAssertEqual(telemetry.fanLease?.held, false)
        XCTAssertEqual(telemetry.fanLease?.holders, 0)
    }

    func testDaemonStatusCapabilitiesFansBatteryAndCurveList() throws {
        let proxy = try connect().proxy

        let status = try value(DaemonStatusDTO.self) { proxy.getDaemonStatus(withReply: $0) }
        XCTAssertEqual(status.configPath, configPath)
        XCTAssertEqual(status.service?.kind, .classic)

        let capabilities = try value(CapabilitiesDTO.self) { proxy.getCapabilities(withReply: $0) }
        XCTAssertEqual(capabilities.fanCount, 1)
        XCTAssertTrue(capabilities.fanControlSupported)
        XCTAssertTrue(capabilities.chargingControlSupported)
        XCTAssertTrue(capabilities.adapterControlSupported)

        let fans = try value(FansStatusDTO.self) { proxy.getFans(withReply: $0) }
        XCTAssertEqual(fans.profile, "auto")
        XCTAssertEqual(fans.fans.first?.minimumRPM, 1000)
        XCTAssertEqual(fans.fans.first?.maximumRPM, 4900)

        _ = try value(BatteryStatusDTO.self) { proxy.getBatteryStatus(withReply: $0) }

        let list = try value(FanCurveListDTO.self) { proxy.listFanCurves(withReply: $0) }
        XCTAssertEqual(list.activeProfile, "auto")
        XCTAssertEqual(list.curves.filter(\.builtin).map(\.spec.name), ["silent", "balanced", "performance"])
    }

    func testAReadThatCannotBeEncodedIsStillAnswered() throws {
        backend.values["F0Ac"] = FanController.float32LittleEndianBytes(.nan)
        let proxy = try connect().proxy
        let reply = try call { proxy.getFans(withReply: $0) }
        XCTAssertNotEqual(reply.data == nil, reply.error == nil, "exactly one of data and error")
    }

    // MARK: Writes

    func testProfileManualAndAutoReachTheFan() throws {
        try requireAdmin()
        let proxy = try connect().proxy

        try write(SetFanProfileRequestDTO(name: "performance")) { proxy.setFanProfile($0, withReply: $1) }
        XCTAssertEqual(backend.values["F0Md"], [1])
        XCTAssertEqual(savedConfig().fan.profile, "performance")

        try write(SetFanManualRequestDTO(index: 0, rpm: 2500, force: false)) { proxy.setFanManual($0, withReply: $1) }
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2500, accuracy: 0.5)

        try write(SetFanAutoRequestDTO(index: nil)) { proxy.setFanAuto($0, withReply: $1) }
        XCTAssertEqual(backend.values["F0Md"], [0])
        XCTAssertEqual(savedConfig().fan.profile, "auto")
    }

    func testSamplingIntervalIsSaved() throws {
        try requireAdmin()
        let proxy = try connect().proxy
        try write(SetSamplingIntervalRequestDTO(seconds: 4)) { proxy.setSamplingInterval($0, withReply: $1) }
        try write(SetSamplingIntervalRequestDTO(seconds: 5, onBattery: true)) { proxy.setSamplingInterval($0, withReply: $1) }
        let saved = savedConfig()
        XCTAssertEqual(saved.fan.interval, 4)
        XCTAssertEqual(saved.fan.battery_interval, 5)
    }

    func testCurveUpsertActivatesItAndDeleteRemovesIt() throws {
        try requireAdmin()
        let proxy = try connect().proxy
        let spec = FanCurveSpec(name: "flat", points: [FanCurveSpecPoint(50, .percent(0)), FanCurveSpecPoint(90, .percent(100))])

        try write(UpsertFanCurveRequestDTO(spec: spec, activate: true)) { proxy.upsertFanCurve($0, withReply: $1) }
        XCTAssertEqual(savedConfig().fan.curves.map(\.name), ["flat"])
        XCTAssertEqual(savedConfig().fan.profile, "flat")
        XCTAssertEqual(try XCTUnwrap(backend.float("F0Tg")), 2950, accuracy: 0.5, "70C is halfway up the curve")

        try write(DeleteFanCurveRequestDTO(name: "flat")) { proxy.deleteFanCurve($0, withReply: $1) }
        XCTAssertTrue(savedConfig().fan.curves.isEmpty)
        XCTAssertEqual(savedConfig().fan.profile, "auto")
        XCTAssertEqual(backend.values["F0Md"], [0])
    }

    func testChargeLimitIsSavedAndForceDischargeDefaultsToOff() throws {
        try requireAdmin()
        let proxy = try connect().proxy

        try write(SetChargeLimitRequestDTO(limit: "70-80", forceDischarge: true)) { proxy.setChargeLimit($0, withReply: $1) }
        XCTAssertEqual(savedConfig().battery.limit, "70-80")
        XCTAssertTrue(savedConfig().battery.force_discharge)

        try write(SetChargeLimitRequestDTO(limit: "60", forceDischarge: nil)) { proxy.setChargeLimit($0, withReply: $1) }
        XCTAssertEqual(savedConfig().battery.limit, "60")
        XCTAssertFalse(savedConfig().battery.force_discharge)
    }

    func testChargingAndAdapterSwitchesReachTheSMC() throws {
        try requireAdmin()
        let proxy = try connect().proxy

        // With a 100 % limit the policy re-enables charging right away, so read the writes.
        try write(SetEnabledRequestDTO(enabled: false)) { proxy.setChargingEnabled($0, withReply: $1) }
        daemon.queue.sync {
            XCTAssertTrue(backend.writes.contains { $0.key == "CH0B" && $0.bytes == [2] }, "writes: \(backend.writes)")
        }

        try write(SetEnabledRequestDTO(enabled: false)) { proxy.setAdapterEnabled($0, withReply: $1) }
        XCTAssertEqual(backend.values["CHIE"], [1])
        try write(SetEnabledRequestDTO(enabled: true)) { proxy.setAdapterEnabled($0, withReply: $1) }
        XCTAssertEqual(backend.values["CHIE"], [0])
    }

    func testReloadConfigPicksUpTheFile() throws {
        try requireAdmin()
        let proxy = try connect().proxy
        try "[fan]\ninterval = 5\n".write(toFile: configPath, atomically: true, encoding: .utf8)
        let reply = try call { proxy.reloadConfig(withReply: $0) }
        XCTAssertNil(reply.error)
        XCTAssertEqual(daemon.queue.sync { daemon.config.fan.interval }, 5)
    }

    func testRestartIsRefusedOnAClassicInstall() throws {
        try requireAdmin()
        let restarted = expectation(description: "must not terminate")
        restarted.isInverted = true
        daemon.terminate = { restarted.fulfill() }
        let proxy = try connect().proxy

        let reply = try call { proxy.restartService(withReply: $0) }

        XCTAssertNil(reply.data)
        XCTAssertFalse((reply.error ?? "").isEmpty)
        wait(for: [restarted], timeout: 0.6) // the restart would fire 0.3 s after the reply
    }

    func testRestartOnAnAppInstallAnswersThenTerminates() throws {
        try requireAdmin()
        daemon.service = DaemonServiceDTO(kind: .app)
        let restarted = expectation(description: "terminate")
        daemon.terminate = { restarted.fulfill() }
        let proxy = try connect().proxy

        let reply = try call { proxy.restartService(withReply: $0) }

        XCTAssertNil(reply.error)
        XCTAssertNotNil(reply.data)
        wait(for: [restarted], timeout: 5)
    }

    // MARK: Errors

    func testMalformedRequestsAreAnsweredWithAnErrorAndChangeNothing() throws {
        try requireAdmin()
        let proxy = try connect().proxy
        for (name, send) in decodingWrites(proxy) {
            for payload in [Data(), Data("not json".utf8), Data("{}".utf8), Data(#"{"name":7,"index":"x","enabled":"x","limit":1,"action":"?","seconds":"x","spec":1}"#.utf8)] {
                // `{}` is a whole request where every field is optional.
                if payload == Data("{}".utf8), name == "setFanAuto" { continue }
                let reply = try call { send(payload, $0) }
                XCTAssertNil(reply.data, name)
                XCTAssertFalse((reply.error ?? "").isEmpty, name)
            }
        }
        assertNothingChanged()
    }

    func testDaemonErrorsReachTheClientAsText() throws {
        try requireAdmin()
        let proxy = try connect().proxy

        let missing = try reply(to: SetFanProfileRequestDTO(name: "no-such-curve")) { proxy.setFanProfile($0, withReply: $1) }
        XCTAssertNil(missing.data)
        XCTAssertTrue(missing.error?.contains("no-such-curve") == true, missing.error ?? "no error")

        backend.failingWriteKeys = ["F0Md"]
        let refused = try reply(to: SetFanManualRequestDTO(index: 0, rpm: 2500, force: false)) { proxy.setFanManual($0, withReply: $1) }
        XCTAssertNil(refused.data)
        XCTAssertFalse((refused.error ?? "").isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configPath))
    }

    // MARK: Authorization

    func testWritesWithoutAConnectionAreRefused() throws {
        weak var gone: NSXPCConnection?
        let service: XPCService = autoreleasepool {
            let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
            gone = connection
            let service = XPCService(daemon: daemon, connection: connection, owner: UUID())
            // Only a resumed, then invalidated, connection is ever deallocated.
            connection.resume()
            connection.invalidate()
            return service
        }
        let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in gone == nil }, object: nil)
        wait(for: [released], timeout: 5)
        // With the connection still alive the calls below would be judged on its user.
        try XCTSkipIf(gone != nil, "the connection was not deallocated")

        XCTAssertThrowsError(try service.authorizeWrite()) { error in
            guard case DaemonError.unauthorized = error else { return XCTFail("\(error)") }
        }
        var writes = decodingWrites(service).map { name, send in
            (name, { (reply: @escaping Reply) in send(Data("{}".utf8), reply) })
        }
        writes.append(("reloadConfig", { service.reloadConfig(withReply: $0) }))
        writes.append(("restartService", { service.restartService(withReply: $0) }))
        for (name, send) in writes {
            let reply = try call(send)
            XCTAssertNil(reply.data, name)
            XCTAssertEqual(reply.error, DaemonError.unauthorized.description, name)
        }
        assertNothingChanged()
    }

    func testAnUnknownUserIsNotAnAdministrator() {
        XCTAssertNil(getpwuid(uid_t(3_999_999_999)))
        XCTAssertFalse(XPCService.userIsAdmin(uid_t(3_999_999_999)))
        XCTAssertTrue(XPCService.userIsAdmin(0))
    }

    // MARK: Connection lifetime

    func testATemporaryProfileComesBackWhenItsOwnConnectionEnds() throws {
        try requireAdmin()
        let bystander = try connect()
        let tester = try connect()
        try write(SetFanProfileRequestDTO(name: "silent")) { bystander.proxy.setFanProfile($0, withReply: $1) }
        try write(FanLeaseRequestDTO(action: .hold)) { bystander.proxy.setFanLease($0, withReply: $1) }
        try write(SetFanProfileRequestDTO(name: "performance", temporary: true)) { tester.proxy.setFanProfile($0, withReply: $1) }
        XCTAssertEqual(profile(), "performance")

        // Another client leaving does not end the test run; its lease going
        // away shows the daemon handled the disconnect.
        bystander.connection.invalidate()
        eventually("bystander gone") { self.daemon.fanLeaseHolders.isEmpty }
        XCTAssertEqual(profile(), "performance")

        tester.connection.invalidate()
        eventually("profile put back") { self.daemon.config.fan.profile == "silent" }
        XCTAssertEqual(savedConfig().fan.profile, "silent")
    }

    func testAPermanentProfileStaysWhenTheConnectionEndsAndItsLeaseIsDropped() throws {
        try requireAdmin()
        let client = try connect()
        try write(FanLeaseRequestDTO(action: .hold)) { client.proxy.setFanLease($0, withReply: $1) }
        try write(SetFanProfileRequestDTO(name: "performance")) { client.proxy.setFanProfile($0, withReply: $1) }
        XCTAssertEqual(backend.values["F0Md"], [1])
        let held = try value(TelemetryDTO.self) { client.proxy.getTelemetry(withReply: $0) }
        XCTAssertEqual(held.fanLease?.held, true)

        client.connection.invalidate()

        eventually("fans handed back") { self.daemon.fanLeaseHolders.isEmpty && self.backend.values["F0Md"] == [0] }
        XCTAssertEqual(profile(), "performance")
        XCTAssertEqual(savedConfig().fan.profile, "performance")
    }

    // MARK: Helpers

    private typealias Reply = (Data?, String?) -> Void

    private func requireAdmin() throws {
        try XCTSkipUnless(geteuid() == 0 || XPCService.userIsAdmin(geteuid()), "XPC writes need an administrator")
    }

    private func makeDaemon(backend: PulseFakeSMC) -> PulseDaemon {
        backend.values["F0Md"] = [0]
        backend.values["F0Tg"] = FanController.float32LittleEndianBytes(0)
        backend.values["F0Mn"] = FanController.float32LittleEndianBytes(1000)
        backend.values["F0Mx"] = FanController.float32LittleEndianBytes(4900)
        backend.values["BUIC"] = [85]
        backend.values["CH0B"] = [0]
        backend.values["CH0C"] = [0]
        backend.values["CHIE"] = [0]
        backend.setTemperature(70)
        var capabilities = Capabilities(
            fans: [FanCapability(index: 0, actualKey: "F0Ac", targetKey: "F0Tg", minimumKey: "F0Mn", maximumKey: "F0Mx", modeKey: "F0Md")],
            ftstAvailable: false
        )
        capabilities.chargingControl = SMCControlKeyGroup(
            identifier: "CH0B+CH0C", statusKey: "CH0B", requiredKeys: ["CH0B", "CH0C"],
            enableWrites: [SMCKeyWrite(key: "CH0B", bytes: [0]), SMCKeyWrite(key: "CH0C", bytes: [0])],
            disableWrites: [SMCKeyWrite(key: "CH0B", bytes: [2]), SMCKeyWrite(key: "CH0C", bytes: [2])]
        )
        capabilities.adapterControl = SMCControlKeyGroup(
            identifier: "CHIE", statusKey: "CHIE", requiredKeys: ["CHIE"],
            enableWrites: [SMCKeyWrite(key: "CHIE", bytes: [0])],
            disableWrites: [SMCKeyWrite(key: "CHIE", bytes: [1])]
        )
        capabilities.batteryKeys = ["BUIC"]
        return PulseDaemon(backend: backend, reader: SensorReader(backend: backend),
                           capabilities: capabilities, configPath: configPath)
    }

    /// What a restarted daemon would read from the config file.
    private func savedConfig() -> DaemonConfig {
        let reader = makeDaemon(backend: PulseFakeSMC())
        XCTAssertNil(reader.configError)
        return reader.config
    }

    private func profile() -> String {
        daemon.queue.sync { daemon.config.fan.profile }
    }

    private func assertNothingChanged(file: StaticString = #filePath, line: UInt = #line) {
        daemon.queue.sync {
            XCTAssertTrue(backend.writes.isEmpty, "writes: \(backend.writes)", file: file, line: line)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: configPath), file: file, line: line)
    }

    private func connect() throws -> (connection: NSXPCConnection, proxy: PulseDaemonXPCProtocol) {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: PulseDaemonXPCProtocol.self)
        connection.resume()
        connections.append(connection)
        // A broken connection shows up as a reply that never comes (see `call`).
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { error in
            XCTFail("XPC failed: \(error)")
        } as? PulseDaemonXPCProtocol)
        return (connection, proxy)
    }

    /// Every write that decodes a request.
    private func decodingWrites(_ target: PulseDaemonXPCProtocol) -> [(String, (Data, @escaping Reply) -> Void)] {
        [
            ("setChargeLimit", { target.setChargeLimit($0, withReply: $1) }),
            ("setFanManual", { target.setFanManual($0, withReply: $1) }),
            ("setFanAuto", { target.setFanAuto($0, withReply: $1) }),
            ("setFanProfile", { target.setFanProfile($0, withReply: $1) }),
            ("setChargingEnabled", { target.setChargingEnabled($0, withReply: $1) }),
            ("setAdapterEnabled", { target.setAdapterEnabled($0, withReply: $1) }),
            ("upsertFanCurve", { target.upsertFanCurve($0, withReply: $1) }),
            ("deleteFanCurve", { target.deleteFanCurve($0, withReply: $1) }),
            ("setSamplingInterval", { target.setSamplingInterval($0, withReply: $1) }),
            ("setFanLease", { target.setFanLease($0, withReply: $1) })
        ]
    }

    private func call(_ send: (@escaping Reply) -> Void) throws -> (data: Data?, error: String?) {
        let answered = expectation(description: "reply")
        let box = ReplyBox()
        send { data, error in
            box.value = (data, error)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        return try XCTUnwrap(box.value)
    }

    private func value<T: Decodable>(_ type: T.Type, _ send: (@escaping Reply) -> Void) throws -> T {
        let reply = try call(send)
        XCTAssertNil(reply.error)
        return try PulseXPCCoding.decode(type, from: XCTUnwrap(reply.data))
    }

    private func reply<T: Encodable>(to request: T, _ send: (Data, @escaping Reply) -> Void) throws -> (data: Data?, error: String?) {
        let data = try PulseXPCCoding.encode(request)
        return try call { send(data, $0) }
    }

    /// A write that must succeed.
    private func write<T: Encodable>(_ request: T, file: StaticString = #filePath, line: UInt = #line,
                                     _ send: (Data, @escaping Reply) -> Void) throws {
        let answer = try reply(to: request, send)
        XCTAssertNil(answer.error, file: file, line: line)
        XCTAssertNotNil(answer.data, file: file, line: line)
    }

    /// Polls daemon state on its queue: disconnect handling has no completion to wait on.
    private func eventually(_ what: String, _ condition: @escaping () -> Bool) {
        let daemon = self.daemon!
        let met = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in daemon.queue.sync(execute: condition) }, object: nil)
        wait(for: [met], timeout: 10)
    }
}

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (data: Data?, error: String?)?
    var value: (data: Data?, error: String?)? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
