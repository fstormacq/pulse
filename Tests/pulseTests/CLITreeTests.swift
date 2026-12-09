import ArgumentParser
import Foundation
import PolicyEngine
import PulseClient
import PulseProtocol
import SMCCore
import XCTest
@testable import pulse

/// The command tree of Pulse 2.0: what each line parses to, and what the old names do now.
final class CLITreeTests: XCTestCase {
    private func parse(_ arguments: [String]) throws -> ParsableCommand {
        try PulseCLI.parseAsRoot(arguments)
    }

    func testBareCommandIsStatus() throws {
        XCTAssertTrue(try parse([]) is Status)
        XCTAssertTrue(try parse(["status", "--json"]) is Status)
        XCTAssertTrue(try parse(["--json"]) is Status)
    }

    func testEveryCommandParses() throws {
        XCTAssertTrue(try parse(["profile"]) is ProfileCommand)
        XCTAssertTrue(try parse(["profile", "balanced"]) is ProfileCommand)
        XCTAssertTrue(try parse(["profile", "--json"]) is ProfileCommand)
        XCTAssertTrue(try parse(["curve", "list", "--json"]) is CurveList)
        XCTAssertTrue(try parse(["curve", "show", "balanced", "--fan", "1"]) is CurveShow)
        XCTAssertTrue(try parse(["curve", "set", "night", "--shape", "linear", "--start", "60", "--end", "90", "--activate"]) is CurveSet)
        XCTAssertTrue(try parse(["curve", "delete", "night"]) is CurveDelete)
        XCTAssertTrue(try parse(["fan", "set", "40%", "--fan", "1", "--force"]) is FanSet)
        XCTAssertTrue(try parse(["fan", "auto", "--fan", "0"]) is FanAuto)
        XCTAssertTrue(try parse(["stress"]) is StressCommand)
        XCTAssertTrue(try parse(["stress", "balanced", "auto", "--load", "60", "--cool", "30", "--settle", "0", "--cpu-only", "--csv", "x.csv", "--json"]) is StressCommand)
        XCTAssertTrue(try parse(["battery"]) is BatteryShow)
        XCTAssertTrue(try parse(["battery", "--json"]) is BatteryShow)
        XCTAssertTrue(try parse(["battery", "limit", "70-80", "--force-discharge"]) is BatteryLimit)
        XCTAssertTrue(try parse(["battery", "charge", "100"]) is BatteryCharge)
        XCTAssertTrue(try parse(["battery", "discharge", "60"]) is BatteryDischarge)
        XCTAssertTrue(try parse(["battery", "adapter", "off"]) is BatteryAdapter)
        XCTAssertTrue(try parse(["battery", "charging", "on"]) is BatteryCharging)
        XCTAssertTrue(try parse(["config"]) is ConfigCommand)
        XCTAssertTrue(try parse(["config", "interval", "3"]) is ConfigCommand)
        XCTAssertTrue(try parse(["config", "--json"]) is ConfigCommand)
        XCTAssertTrue(try parse(["service", "install"]) is ServiceInstall)
        XCTAssertTrue(try parse(["service", "uninstall"]) is ServiceUninstall)
        XCTAssertTrue(try parse(["service", "restart"]) is ServiceRestart)
        XCTAssertTrue(try parse(["service", "status", "--json"]) is ServiceStatus)
        XCTAssertTrue(try parse(["service", "logs", "--last", "10m"]) is ServiceLogs)
        XCTAssertTrue(try parse(["service", "plist", "--app-service"]) is ServicePlist)
        XCTAssertTrue(try parse(["doctor", "--test-fans", "--keys"]) is Doctor)
    }

    func testOldCommandsAreGone() {
        for old in [["sensors"], ["power"], ["power", "status"], ["debug", "keys"], ["debug", "write", "FS!", "01"],
                    ["daemon", "install"], ["daemon", "status"], ["daemon", "ping"],
                    ["fan", "status"], ["fan", "profile", "auto"], ["fan", "interval"], ["fan", "follow-app"],
                    ["fan", "curve", "list"], ["fan", "stress", "auto"], ["battery", "maintain", "80"]] {
            XCTAssertThrowsError(try parse(old), "\(old.joined(separator: " ")) must not parse")
        }
    }

    func testRootHelpListsTheNewTree() {
        let help = PulseCLI.helpMessage()
        for name in ["status", "profile", "curve", "fan", "stress", "battery", "config", "service", "doctor"] {
            XCTAssertTrue(help.contains("  \(name)"), "\(name) is missing from the help")
        }
        for gone in ["sensors", "power ", "debug", "daemon"] {
            XCTAssertFalse(help.contains("  \(gone)"), "\(gone) is still in the help")
        }
        XCTAssertFalse(help.contains("plist"), "plist stays hidden")
    }

    func testProfileJSONNeedsNoName() {
        XCTAssertThrowsError(try ProfileCommand.parse(["balanced", "--json"]))
    }

    // MARK: status --watch

    func testWatchRefusals() {
        XCTAssertNil(StatusWatch.refusal(json: false, watch: false, stdoutIsTerminal: false))
        XCTAssertNil(StatusWatch.refusal(json: false, watch: true, stdoutIsTerminal: true))
        XCTAssertNotNil(StatusWatch.refusal(json: true, watch: true, stdoutIsTerminal: true))
        XCTAssertTrue(StatusWatch.refusal(json: false, watch: true, stdoutIsTerminal: false)?.contains("terminal") == true)
        XCTAssertThrowsError(try Status.parse(["--watch", "--json"]))
        XCTAssertNoThrow(try Status.parse(["--watch"]))
    }

    func testWatchFrameRedrawsInPlace() {
        let frame = StatusWatch.frame(["one", "two"])
        XCTAssertEqual(frame, "\u{1B}[Hone\u{1B}[K\ntwo\u{1B}[K\n\u{1B}[J")
        XCTAssertEqual(StatusWatch.enterScreen, "\u{1B}[?1049h\u{1B}[?25l")
        XCTAssertEqual(StatusWatch.leaveScreen, "\u{1B}[?25h\u{1B}[?1049l")
    }

    func testWatchFollowsTheSamplingInterval() {
        XCTAssertEqual(StatusWatch.delay(samplingInterval: 4), 4)
        XCTAssertEqual(StatusWatch.delay(samplingInterval: nil), 2, "no daemon: 2 s")
        XCTAssertEqual(StatusWatch.delay(samplingInterval: 0), 1)
    }

    func testPlainPulseIsTheLiveViewOnlyInATerminal() {
        XCTAssertEqual(PulseCLI.defaultArguments([], stdoutIsTerminal: true), ["status", "--watch"])
        XCTAssertEqual(PulseCLI.defaultArguments([], stdoutIsTerminal: false), [], "piped: one reading")
        XCTAssertEqual(PulseCLI.defaultArguments(["status"], stdoutIsTerminal: true), ["status"], "pulse status stays one reading")
        XCTAssertEqual(PulseCLI.defaultArguments(["--json"], stdoutIsTerminal: true), ["--json"])
    }

    func testWatchWakesJustAfterTheDaemonsNextRead() {
        let now = Date()
        XCTAssertEqual(StatusWatch.delay(samplingInterval: 2, nextSampleAt: now.addingTimeInterval(0.8), now: now), 0.95, accuracy: 0.001)
    }

    func testStatusUsesTheSamplesPowerMemoryAndSmoothing() {
        let memory = MemoryStatus(totalBytes: 16 * MemoryStatus.gigabyte, appBytes: 4 * MemoryStatus.gigabyte, wiredBytes: 0,
                                  compressedBytes: 0, swapUsedBytes: 0, swapTotalBytes: 0)
        let telemetry = TelemetryDTO(
            timestamp: Date(), daemonVersion: "2.0.0", profile: "auto",
            temperatures: [TemperatureDTO(key: "Tp01", group: "Tp", celsius: 70)],
            fans: [FanStatusDTO(index: 0, actualRPM: 2954, targetRPM: 2954, minimumRPM: 1000, maximumRPM: 5000, mode: "auto")],
            curve: [], power: [PowerReadingDTO(key: "PSTR", name: "System Power", value: 6.24, unit: "W")],
            safety: SafetyStateDTO(latched: false, ceilingCelsius: 100, lastTripReason: nil), lastError: nil,
            samplingInterval: 2, sampleID: 42, nextSampleAt: Date(),
            smoothedGroups: [SmoothedGroupDTO(group: "Tp", averageCelsius: 64.4, maximumCelsius: 66.6)], memory: memory
        )
        var report = StatusReport(telemetry: telemetry, daemon: .init(running: true, version: "2.0.0", message: nil), conflicts: [])
        report.powerWatts = telemetry.powerWatts
        report.thermal = PowerSnapshot(timestamp: Date(), thermalPressure: .nominal, cpu: CPUThrottleStatus(recorded: false),
                                       packagePowerWatts: nil, systemPowerWatts: 30, inputVoltage: nil, inputCurrent: nil)
        XCTAssertEqual(report.sampleID, 42)
        XCTAssertEqual(report.memory, memory, "the daemon's memory reading, not the CLI's")
        let text = report.humanDescription
        XCTAssertTrue(text.contains("64 °C  max 67 °C"), text)
        XCTAssertTrue(text.contains("2950 RPM"), text)
        XCTAssertTrue(text.contains("6.2 W · thermal pressure"), "the sample's power, not the CLI's own read: \(text)")
    }

    private func report(thermal: PowerSnapshot? = nil, battery: BatteryStatusDTO? = nil) -> StatusReport {
        var report = StatusReport(
            timestamp: Date(timeIntervalSince1970: 0), daemon: .init(running: true, version: "2.0.0", message: nil), profile: "balanced",
            temperatures: [TemperatureDTO(key: "Tp01", group: "Tp", celsius: 50)],
            fans: [FanStatusDTO(index: 0, actualRPM: 3000, targetRPM: 3000, minimumRPM: 1000, maximumRPM: 5000, mode: "manual")],
            curve: [], power: [], safety: nil, conflicts: [], memory: nil
        )
        report.thermal = thermal
        report.battery = battery
        return report
    }

    func testStatusLinesAreAPureFunctionOfTheSnapshot() {
        let snapshot = report()
        XCTAssertEqual(snapshot.lines, snapshot.lines)
        XCTAssertEqual(snapshot.lines.joined(separator: "\n") + "\n", snapshot.humanDescription)
        XCTAssertTrue(snapshot.lines.first?.contains("profile balanced") == true)
        XCTAssertFalse(snapshot.humanDescription.contains("\nPower\n"), "no power block without data")
        XCTAssertFalse(snapshot.humanDescription.contains("\nBattery\n"))
    }

    func testStatusShowsThermalPressureAndBattery() {
        let thermal = PowerSnapshot(
            timestamp: Date(), thermalPressure: .fair, cpu: CPUThrottleStatus(recorded: true, speedLimitPercent: 80),
            packagePowerWatts: 0, systemPowerWatts: 12.34, inputVoltage: nil, inputCurrent: nil
        )
        let battery = BatteryStatusDTO(
            timestamp: Date(), chargePercent: 72, isCharging: true, pluggedIn: true, chargingControlSupported: true,
            adapterControlSupported: true, chargingControlGroup: nil, adapterControlGroup: nil, configuredLimit: "80",
            lowerBound: 75, upperBound: 80, sleepPolicy: "x", message: nil, timeToEmptyMinutes: nil, timeToFullMinutes: 80
        )
        let text = report(thermal: thermal, battery: battery).humanDescription
        XCTAssertTrue(text.contains("12 W · thermal pressure fair · CPU throttled to 80%"), text)
        XCTAssertTrue(text.contains("72%  charging · limit 80 · 1h 20m to full"), text)
    }

    func testStatusJSONGainsOnlyOptionalFields() throws {
        let json = try CLIJSON.encodeString(report())
        for key in ["daemon", "fans", "groups", "temperatures", "profile", "curve", "power", "conflicts", "timestamp"] {
            XCTAssertTrue(json.contains("\"\(key)\""), key)
        }
        XCTAssertFalse(json.contains("\"thermal\""), "absent when unknown")
    }

    // MARK: fan set

    private let fans = [
        FanStatusDTO(index: 0, actualRPM: 1000, targetRPM: 1000, minimumRPM: 1000, maximumRPM: 5000, mode: "auto"),
        FanStatusDTO(index: 1, actualRPM: 1200, targetRPM: 1200, minimumRPM: 1200, maximumRPM: 6000, mode: "auto")
    ]

    func testFanSetParsesRPMAndPercent() throws {
        XCTAssertEqual(try FanTarget.parse("2000"), .rpm(2000))
        XCTAssertEqual(try FanTarget.parse(" 40% "), .percent(40))
        XCTAssertEqual(try FanTarget.parse("0%"), .percent(0))
        for bad in ["fast", "max", "-5", "101%", "-1%", "nan", "%"] {
            XCTAssertThrowsError(try FanTarget.parse(bad), bad)
        }
        XCTAssertThrowsError(try FanSet.parse(["abc"]))
        XCTAssertNoThrow(try FanSet.parse(["40%", "--fan", "1"]))
    }

    func testPercentMapsOntoEachFansRange() throws {
        let targets = try FanTarget.targets(.percent(50), fans: fans, index: nil)
        XCTAssertEqual(targets.map(\.index), [0, 1])
        XCTAssertEqual(targets.map(\.rpm), [3000, 3600])
        XCTAssertEqual(try FanTarget.targets(.percent(0), fans: fans, index: 1).map(\.rpm), [1200])
        XCTAssertEqual(try FanTarget.targets(.percent(100), fans: fans, index: 0).map(\.rpm), [5000])
    }

    func testRPMAppliesToEveryFanAsGiven() throws {
        XCTAssertEqual(try FanTarget.targets(.rpm(2500), fans: fans, index: nil).map(\.rpm), [2500, 2500])
        XCTAssertEqual(try FanTarget.targets(.rpm(2500), fans: fans, index: 1).map(\.index), [1])
    }

    func testFanSetErrors() {
        XCTAssertThrowsError(try FanTarget.targets(.rpm(2000), fans: fans, index: 4))
        let unknownRange = [FanStatusDTO(index: 0, actualRPM: 1000, targetRPM: nil, minimumRPM: nil, maximumRPM: nil, mode: "auto")]
        XCTAssertThrowsError(try FanTarget.targets(.percent(40), fans: unknownRange, index: nil))
        XCTAssertNoThrow(try FanTarget.targets(.rpm(2000), fans: unknownRange, index: nil))
    }

    // MARK: config

    func testConfigKeysAndValues() throws {
        XCTAssertEqual(try ConfigChange.parse(key: "interval", value: "3"), .interval(3))
        XCTAssertEqual(try ConfigChange.parse(key: "battery-interval", value: "5"), .batteryInterval(5))
        XCTAssertEqual(try ConfigChange.parse(key: "battery-interval", value: "off"), .batteryInterval(nil))
        XCTAssertEqual(try ConfigChange.parse(key: "follow-app", value: "ON"), .followApp(true))
        XCTAssertEqual(try ConfigChange.parse(key: "follow-app", value: "off"), .followApp(false))
        for (key, value) in [("interval", "0"), ("interval", "6"), ("interval", "off"), ("battery-interval", "9"),
                             ("follow-app", "maybe"), ("colour", "1")] {
            XCTAssertThrowsError(try ConfigChange.parse(key: key, value: value), "\(key) \(value)")
        }
    }

    func testConfigArguments() throws {
        XCTAssertNoThrow(try ConfigCommand.parse([]))
        XCTAssertNoThrow(try ConfigCommand.parse(["interval"]))
        XCTAssertNoThrow(try ConfigCommand.parse(["interval", "2"]))
        XCTAssertThrowsError(try ConfigCommand.parse(["interval", "9"]))
        XCTAssertThrowsError(try ConfigCommand.parse(["bogus"]))
        XCTAssertThrowsError(try ConfigCommand.parse(["interval", "2", "--json"]))
    }

    func testConfigReportLines() {
        let report = ConfigReport(interval: 2, batteryInterval: nil, followApp: true)
        XCTAssertEqual(report.lines(), [
            "interval          2 s",
            "battery-interval  off (same as interval)",
            "follow-app        on"
        ])
    }

    // MARK: battery

    func testBatteryLimitValues() throws {
        XCTAssertEqual(try BatteryLimitValue.parse("80").limit, "80")
        XCTAssertEqual(try BatteryLimitValue.parse("70-80").limit, "70-80")
        XCTAssertTrue(try BatteryLimitValue.parse("OFF").isOff)
        XCTAssertEqual(try BatteryLimitValue.parse("off").limit, "100")
        for bad in ["stop", "0", "150", "80-70", "a-b", "70-", "-80", "70-80-90", ""] {
            XCTAssertThrowsError(try BatteryLimitValue.parse(bad), bad)
        }
        XCTAssertThrowsError(try BatteryLimit.parse(["off", "--force-discharge"]))
        XCTAssertThrowsError(try BatteryCharge.parse(["101"]))
        XCTAssertThrowsError(try BatteryAdapter.parse(["maybe"]))
    }

    // MARK: doctor --keys

    private struct FakeSMC: SMCKeyBackend {
        var values: [String: SMCReadValue]
        func enumerateKeys(limit: Int?) throws -> [String] { values.keys.sorted() }
        func readKeyInfo(_ key: String) throws -> SMCKeyInfo {
            guard let value = values[key] else { throw SMCError.notFound }
            return value.info
        }
        func readValue(_ key: String) throws -> SMCReadValue {
            guard let value = values[key] else { throw SMCError.notFound }
            return value
        }
    }

    func testKeyListingDecodesAndFallsBackToBytes() throws {
        let flt = try FourCharCode.make("flt ")
        let ui8 = try FourCharCode.make("ui8 ")
        let odd = try FourCharCode.make("{xyz")
        var bytes: [UInt8] = []
        withUnsafeBytes(of: Float(1234.5).bitPattern.littleEndian) { bytes = Array($0) }
        let backend = FakeSMC(values: [
            "F0Ac": SMCReadValue(key: "F0Ac", info: SMCKeyInfo(dataSize: 4, dataType: flt), bytes: bytes),
            "FNum": SMCReadValue(key: "FNum", info: SMCKeyInfo(dataSize: 1, dataType: ui8), bytes: [2]),
            "ZZZZ": SMCReadValue(key: "ZZZZ", info: SMCKeyInfo(dataSize: 3, dataType: odd), bytes: [0xde, 0xad, 0x01])
        ])
        let lines = try SMCKeyListing.lines(backend: backend)
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("F0Ac  flt   4   1234.500"), lines[0])
        XCTAssertTrue(lines[1].hasPrefix("FNum  ui8   1   2 (02)"), lines[1])
        XCTAssertTrue(lines[2].hasSuffix("de ad 01"), lines[2])
    }

    func testKeyListingReportsUnreadableKeys() throws {
        struct Broken: SMCKeyBackend {
            func enumerateKeys(limit: Int?) throws -> [String] { ["AAAA"] }
            func readKeyInfo(_ key: String) throws -> SMCKeyInfo { SMCKeyInfo(dataSize: 2, dataType: try FourCharCode.make("ui16")) }
            func readValue(_ key: String) throws -> SMCReadValue { throw SMCError.notFound }
        }
        let lines = try SMCKeyListing.lines(backend: Broken())
        XCTAssertTrue(lines[0].hasSuffix("unreadable"), lines[0])
        XCTAssertThrowsError(try Doctor.parse(["--keys", "--json"]))
    }

    // MARK: status styling

    func testPlainStatusHasNoEscapeCodes() {
        XCTAssertFalse(report().humanDescription.contains("\u{1B}"))
    }

    func testColouredStatusKeepsTheSameTextAndColumns() {
        let plain = report().lines(style: .plain)
        let coloured = report().lines(style: StatusStyle(color: true, barWidth: 20))
        let stripped = coloured.map { $0.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression) }
        XCTAssertEqual(stripped, plain)
        XCTAssertTrue(coloured.joined().contains("\u{1B}[32m"))
    }

    func testBarsFillAndClamp() {
        let paint = Paint(enabled: false)
        XCTAssertEqual(paint.bar(0.5, width: 10, level: .ok), "█████░░░░░")
        XCTAssertEqual(paint.bar(2, width: 4, level: .ok), "████")
        XCTAssertEqual(paint.bar(.nan, width: 4, level: .ok), "░░░░")
    }

    func testLevelsFollowTheCeiling() {
        XCTAssertEqual(TemperatureLevel(celsius: 60, ceiling: 100), .ok)
        XCTAssertEqual(TemperatureLevel(celsius: 75, ceiling: 100), .warm)
        XCTAssertEqual(TemperatureLevel(celsius: 92, ceiling: 100), .hot)
        XCTAssertEqual(StatusStyle.barWidth(columns: 40), 8)
        XCTAssertEqual(StatusStyle.barWidth(columns: 200), 24)
    }

    func testNoColorTurnsColoursOff() {
        XCTAssertFalse(StatusStyle.forTerminal(environment: ["NO_COLOR": "1"]).color)
    }
}
