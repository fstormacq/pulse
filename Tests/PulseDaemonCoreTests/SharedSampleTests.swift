import Foundation
import XCTest
@testable import PulseDaemonCore
@testable import SMCCore
import PolicyEngine
import ProductIdentity
import PulseProtocol

/// One read of the sensors, served to every client until the next: `pulse
/// status --watch` and the menu bar show the same sample, never two reads
/// taken at different moments.
final class SharedSampleTests: XCTestCase {
    private var configPath: String!
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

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

    func testClientsAskingBetweenTwoReadsShareOneSample() {
        let (backend, daemon) = makeDaemon()
        let first = daemon.telemetry(now: start)
        XCTAssertNotNil(first.sampleID)
        XCTAssertEqual(first.timestamp, start)

        backend.reads = []
        let second = daemon.telemetry(now: start.addingTimeInterval(1.2))
        XCTAssertEqual(second.sampleID, first.sampleID, "a second client gets the same sample")
        XCTAssertEqual(second.temperatures, first.temperatures)
        XCTAssertEqual(second.power, first.power)
        XCTAssertEqual(second.memory, first.memory)
        XCTAssertEqual(second.smoothedGroups, first.smoothedGroups)
        XCTAssertTrue(backend.reads.isEmpty, "serving a sample reads nothing: \(backend.reads)")
    }

    func testWhileClientsWatchTicksReadAndRequestsOnlyServe() {
        let (backend, daemon) = makeDaemon()
        let first = daemon.telemetry(now: start)

        backend.reads = []
        daemon.samplingTickLocked(now: start.addingTimeInterval(1))
        XCTAssertFalse(backend.reads.contains("Tp01"), "not due yet (2 s interval)")

        backend.setTemperature(61)
        daemon.samplingTickLocked(now: start.addingTimeInterval(2))
        XCTAssertTrue(backend.reads.contains("Tp01"), "in auto, a watched daemon still reads on its own clock")
        XCTAssertTrue(backend.reads.contains("PDTR"), "with power, since clients show it")

        backend.reads = []
        let next = daemon.telemetry(now: start.addingTimeInterval(2.15))
        XCTAssertTrue(backend.reads.isEmpty, "the request is served the tick's sample: \(backend.reads)")
        XCTAssertEqual(next.sampleID, first.sampleID.map { $0 + 1 })
        XCTAssertEqual(next.temperatures.first?.celsius ?? 0, 61, accuracy: 0.01)
        XCTAssertEqual(next.timestamp, start.addingTimeInterval(2))
    }

    func testReadsStopOnceClientsLeaveInAuto() {
        let (backend, daemon) = makeDaemon()
        _ = daemon.telemetry(now: start)
        var sampled: [Int] = []
        for second in 1...8 {
            backend.reads = []
            daemon.samplingTickLocked(now: start.addingTimeInterval(TimeInterval(second)))
            if backend.reads.contains("Tp01") { sampled.append(second) }
        }
        XCTAssertEqual(sampled, [2, 4], "two intervals and a margin after the last request, then nothing")
    }

    func testCurveTicksSkipPowerUntilAClientAsks() throws {
        let (backend, daemon) = makeDaemon()
        try daemon.upsertFanCurve(
            FanCurveSpec(name: "test", shape: try FanCurveShape(kind: .linear, startCelsius: 60, endCelsius: 95, maximumFraction: 1)),
            activate: true
        )
        backend.reads = []
        daemon.samplingTickLocked(now: start)
        XCTAssertTrue(backend.reads.contains("Tp01"))
        XCTAssertFalse(backend.reads.contains("PDTR"), "no client: the curve needs temperatures only")

        let id = daemon.sample?.id
        let telemetry = daemon.telemetry(now: start.addingTimeInterval(0.5))
        XCTAssertEqual(telemetry.sampleID, id, "the curve's sample, completed for the client")
        XCTAssertEqual(telemetry.power.first { $0.key == "PDTR" }?.value ?? -1, 12, accuracy: 0.01)
        XCTAssertNotNil(telemetry.memory)

        backend.reads = []
        _ = daemon.telemetry(now: start.addingTimeInterval(0.7))
        XCTAssertTrue(backend.reads.isEmpty, "power is read once per sample: \(backend.reads)")
    }

    func testNextSampleAtFollowsTheTimerGrid() {
        let (_, daemon) = makeDaemon()
        _ = daemon.telemetry(now: start)
        daemon.samplingTickLocked(now: start.addingTimeInterval(2))
        XCTAssertEqual(daemon.telemetry(now: start.addingTimeInterval(2.15)).nextSampleAt, start.addingTimeInterval(4))

        daemon.samplingTickLocked(now: start.addingTimeInterval(3))
        XCTAssertEqual(daemon.telemetry(now: start.addingTimeInterval(3.5)).nextSampleAt, start.addingTimeInterval(4),
                       "an idle fire of the timer does not move the next read")
    }

    func testARequestAfterAPauseReadsAndMovesTheNextTick() {
        let (backend, daemon) = makeDaemon()
        daemon.samplingTickLocked(now: start)
        backend.reads = []
        // 20 s later, nobody having asked in between: the sample is stale.
        daemon.samplingTickLocked(now: start.addingTimeInterval(20))
        let telemetry = daemon.telemetry(now: start.addingTimeInterval(20.4))
        XCTAssertTrue(backend.reads.contains("Tp01"), "a stale sample is read again on request")
        XCTAssertEqual(telemetry.timestamp, start.addingTimeInterval(20.4))
        XCTAssertEqual(telemetry.nextSampleAt, start.addingTimeInterval(23),
                       "the first fire of the 1 s grid at least one interval after that read")

        backend.reads = []
        daemon.samplingTickLocked(now: start.addingTimeInterval(22))
        XCTAssertFalse(backend.reads.contains("Tp01"), "not due: 1.6 s after the request's read")
        daemon.samplingTickLocked(now: start.addingTimeInterval(23))
        XCTAssertTrue(backend.reads.contains("Tp01"))
    }

    func testGroupsAreSmoothedOverFiveSeconds() {
        let (backend, daemon) = makeDaemon()
        backend.setTemperature(50)
        XCTAssertEqual(daemon.telemetry(now: start).smoothedGroups,
                       [SmoothedGroupDTO(group: "Tp", averageCelsius: 50, maximumCelsius: 50)])

        backend.setTemperature(60)
        let later = daemon.telemetry(now: start.addingTimeInterval(TelemetryDTO.smoothingSeconds + 1.5))
        let expected = 50 + (1 - exp(-(TelemetryDTO.smoothingSeconds + 1.5) / TelemetryDTO.smoothingSeconds)) * 10
        XCTAssertEqual(later.smoothedGroups?.first?.averageCelsius ?? 0, expected, accuracy: 0.01)
        XCTAssertEqual(later.temperatures.first?.celsius ?? 0, 60, accuracy: 0.01, "the sensors themselves stay raw")
    }

    func testMemoryIsReadWithTheSample() {
        let (_, daemon) = makeDaemon()
        XCTAssertEqual(daemon.telemetry(now: start).memory, .sample)
    }

    func testOlderClientsDecodeTheNewTelemetry() throws {
        let (_, daemon) = makeDaemon()
        let telemetry = daemon.telemetry(now: start)
        let decoded = try PulseXPCCoding.decode(TelemetryDTO.self, from: PulseXPCCoding.encode(telemetry))
        XCTAssertEqual(decoded, telemetry)
    }

    // MARK: Helpers

    private func makeDaemon() -> (backend: PulseFakeSMC, daemon: PulseDaemon) {
        let backend = PulseFakeSMC()
        backend.values["F0Md"] = [0]
        backend.values["F0Tg"] = FanController.float32LittleEndianBytes(0)
        backend.values["F0Mn"] = FanController.float32LittleEndianBytes(1000)
        backend.values["F0Mx"] = FanController.float32LittleEndianBytes(4900)
        backend.values["PDTR"] = FanController.float32LittleEndianBytes(12)
        backend.setTemperature(55)
        let daemon = PulseDaemon(
            backend: backend,
            reader: SensorReader(backend: backend),
            capabilities: Capabilities(
                fans: [FanCapability(index: 0, actualKey: "F0Ac", targetKey: "F0Tg", minimumKey: "F0Mn", maximumKey: "F0Mx", modeKey: "F0Md")],
                ftstAvailable: false
            ),
            configPath: configPath
        )
        daemon.readMemory = { .sample }
        return (backend, daemon)
    }
}
