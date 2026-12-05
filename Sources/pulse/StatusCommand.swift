import ArgumentParser
import Darwin
import Foundation
import PolicyEngine
import ProductIdentity
import SMCCore
import PulseClient
import PulseProtocol

// `pulse status`: one compact overview, with a live view (`--watch`).

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Temperatures, fans, profile, power and battery at a glance.",
        discussion: """
        Works without the service too: it then reads the sensors directly and shows no profile.

        Example: \(ProductIdentity.cliName) status --watch
        """
    )

    @Flag(name: .long, help: "Print machine-readable JSON.")
    var json = false

    @Flag(name: .long, help: "Keep the screen up to date until Ctrl-C.")
    var watch = false

    func validate() throws {
        if let message = StatusWatch.refusal(json: json, watch: watch, stdoutIsTerminal: true) { throw ValidationError(message) }
    }

    func run() throws {
        if let message = StatusWatch.refusal(json: json, watch: watch, stdoutIsTerminal: isatty(STDOUT_FILENO) == 1) {
            throw ValidationError(message)
        }
        let client = DaemonClient()
        let connection = try? SMCConnection()
        let reader = connection.map { SensorReader(backend: $0) }
        let power = connection.map { PowerReader(backend: $0) }
        func collect() -> StatusReport { StatusReport.collect(client: client, fallback: reader, power: power) }
        if watch {
            StatusWatch.run(collect: collect)
        } else if json {
            print(try CLIJSON.encodeString(collect()))
        } else {
            print(collect().humanDescription, terminator: "")
        }
    }
}

/// The live view: the alternate screen, redrawn in place, restored on the way out.
enum StatusWatch {
    static let enterScreen = "\u{1B}[?1049h\u{1B}[?25l"
    static let leaveScreen = "\u{1B}[?25h\u{1B}[?1049l"
    static let fallbackSeconds = 2

    static func refusal(json: Bool, watch: Bool, stdoutIsTerminal: Bool) -> String? {
        guard watch else { return nil }
        if json { return "--watch draws a live screen and cannot print JSON. Drop one of the two." }
        if !stdoutIsTerminal { return "--watch needs a terminal. Run '\(ProductIdentity.cliName) status' for a single reading." }
        return nil
    }

    /// One frame: cursor home, every line cleared to its end, then the rest of the screen.
    static func frame(_ lines: [String]) -> String {
        "\u{1B}[H" + lines.map { $0 + "\u{1B}[K\n" }.joined() + "\u{1B}[J"
    }

    /// Seconds to wait before the next frame: the daemon's sampling interval.
    static func delay(samplingInterval: Int?) -> TimeInterval {
        TimeInterval(samplingInterval.map { max(1, $0) } ?? fallbackSeconds)
    }

    static func run(collect: () -> StatusReport) {
        func restore() {
            fputs(leaveScreen, stdout)
            fflush(stdout)
        }
        fputs(enterScreen, stdout)
        fflush(stdout)
        var sources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                fputs(leaveScreen, stdout)
                fflush(stdout)
                exit(0)
            }
            source.resume()
            sources.append(source)
        }
        defer {
            sources.forEach { $0.cancel() }
            restore()
        }
        while true {
            let report = collect()
            fputs(frame(report.lines), stdout)
            fflush(stdout)
            Thread.sleep(forTimeInterval: delay(samplingInterval: report.samplingInterval))
        }
    }
}

struct StatusReport: Codable, Equatable {
    struct DaemonState: Codable, Equatable {
        var running: Bool
        var version: String?
        var message: String?
    }

    struct Fan: Codable, Equatable {
        var index: Int
        var actualRPM: Double?
        var targetRPM: Double?
        var minimumRPM: Double?
        var maximumRPM: Double?
        var percent: Double?
        var mode: String
    }

    var timestamp: Date
    var daemon: DaemonState
    var profile: String?
    var groups: [TemperatureGroupSummary]
    var temperatures: [TemperatureDTO]
    var fans: [Fan]
    var curve: [FanCurveStateDTO]
    var power: [PowerReadingDTO]
    /// Read by the CLI itself, with or without the daemon.
    var memory: MemoryStatus?
    var safety: SafetyStateDTO?
    var conflicts: [FanControlConflict]
    /// Seconds between the daemon's sensor reads; nil without a daemon or from an older one.
    var samplingInterval: Int?
    /// The saved profile, paused while no Pulse app holds the fan lease.
    var pausedProfile: String?
    /// `[fan] follow_app`; nil without a daemon or from one that predates it.
    var followsApp: Bool?
    /// Thermal pressure, CPU throttling and power draw, read by the CLI itself.
    var thermal: PowerSnapshot?
    /// Battery summary from the daemon; nil without a daemon, or on a Mac with no battery.
    var battery: BatteryStatusDTO?

    /// Daemon telemetry when reachable; otherwise a direct, read-only SMC snapshot.
    static func collect(client: DaemonClient, fallback: SensorReader?, power powerReader: PowerReader? = nil) -> StatusReport {
        let conflicts = FanControlConflicts.detect()
        let thermal = powerReader?.snapshot()
        do {
            let telemetry = try client.getTelemetry()
            var report = StatusReport(
                telemetry: telemetry,
                daemon: DaemonState(running: true, version: telemetry.daemonVersion, message: telemetry.lastError),
                conflicts: conflicts
            )
            report.thermal = thermal
            if let battery = try? client.getBatteryStatus(), battery.chargePercent != nil { report.battery = battery }
            return report
        } catch {
            let message = (error as? PulseClientError)?.localizedDescription ?? String(describing: error)
            let snapshot = fallback?.snapshot()
            var report = StatusReport(
                timestamp: snapshot?.timestamp ?? Date(),
                daemon: DaemonState(running: false, version: nil, message: message),
                profile: nil,
                temperatures: (snapshot?.temperatures ?? []).compactMap {
                    $0.celsius.isFinite ? TemperatureDTO(key: $0.key, group: $0.group, celsius: $0.celsius) : nil
                },
                fans: (snapshot?.fans ?? []).map {
                    FanStatusDTO(index: $0.index, actualRPM: $0.actualRPM, targetRPM: $0.targetRPM,
                                 minimumRPM: $0.minimumRPM, maximumRPM: $0.maximumRPM, mode: $0.mode ?? "unknown")
                },
                curve: [],
                power: (snapshot?.power ?? []).compactMap { reading in
                    reading.value.map { PowerReadingDTO(key: reading.key, name: reading.name, value: $0, unit: reading.unit) }
                },
                safety: nil,
                conflicts: conflicts
            )
            report.thermal = thermal
            return report
        }
    }

    init(telemetry: TelemetryDTO, daemon: DaemonState, conflicts: [FanControlConflict]) {
        self.init(
            timestamp: telemetry.timestamp, daemon: daemon, profile: telemetry.profile,
            temperatures: telemetry.temperatures, fans: telemetry.fans, curve: telemetry.curve,
            power: telemetry.power, safety: telemetry.safety, conflicts: conflicts
        )
        samplingInterval = telemetry.currentSamplingInterval
        pausedProfile = telemetry.fanLease?.pausedProfile
        followsApp = telemetry.fanLease?.followsApp
    }

    init(
        timestamp: Date, daemon: DaemonState, profile: String?, temperatures: [TemperatureDTO],
        fans: [FanStatusDTO], curve: [FanCurveStateDTO], power: [PowerReadingDTO],
        safety: SafetyStateDTO?, conflicts: [FanControlConflict], memory: MemoryStatus? = MemoryStatus.current()
    ) {
        self.timestamp = timestamp
        self.daemon = daemon
        self.profile = profile
        self.temperatures = temperatures
        self.groups = TemperatureGroupSummary.summarize(temperatures)
        self.fans = fans.map { fan in
            var percent: Double?
            if let actual = fan.actualRPM, let minimum = fan.minimumRPM, let maximum = fan.maximumRPM, maximum > minimum {
                percent = FanSpeedRange(minimumRPM: minimum, maximumRPM: maximum).fraction(forRPM: actual) * 100
            }
            return Fan(index: fan.index, actualRPM: fan.actualRPM, targetRPM: fan.targetRPM,
                       minimumRPM: fan.minimumRPM, maximumRPM: fan.maximumRPM, percent: percent, mode: fan.mode)
        }
        self.curve = curve
        self.power = power
        self.memory = memory
        self.safety = safety
        self.conflicts = conflicts
    }

    var humanDescription: String { lines.joined(separator: "\n") + "\n" }

    /// The screen, one string per line: a pure function of this snapshot (what `--watch` redraws).
    var lines: [String] {
        var text = render()
        if text.hasSuffix("\n") { text.removeLast() }
        return text.components(separatedBy: "\n")
    }

    private func render() -> String {
        var out = ""
        let daemonText: String
        if daemon.running {
            daemonText = "daemon \(daemon.version ?? "?")"
        } else {
            daemonText = "daemon not running (read-only)"
        }
        out += "\(ProductIdentity.cliName) · \(daemonText)"
        if let profile { out += " · profile \(profile)" }
        if let pausedProfile { out += " (\(pausedProfile) paused: Pulse is closed)" }
        if let samplingInterval { out += " · every \(samplingInterval) s" }
        out += "\n"
        if !daemon.running, let message = daemon.message {
            out += "  \(message)\n"
        }
        if let followsApp {
            out += followsApp
                ? "  Curves run only while Pulse is open (\(ProductIdentity.cliName) config follow-app off keeps them running).\n"
                : "  Curves keep running when Pulse is closed (\(ProductIdentity.cliName) config follow-app).\n"
        }

        out += "\nTemperatures\n"
        if groups.isEmpty { out += "  none readable\n" }
        for group in groups {
            var line = "  " + pad(group.label, 8)
            if let average = group.averageCelsius, let maximum = group.maximumCelsius, let hottest = group.hottestKey {
                line += "avg " + pad(celsius(average), 9) + "max " + pad(celsius(maximum), 9) + pad("(\(hottest))", 7)
            } else {
                line += pad("sensors off (powered down)", 39)
            }
            line += "· \(group.count) sensor\(group.count == 1 ? "" : "s")"
            if group.inactiveCount > 0, group.averageCelsius != nil { line += ", \(group.inactiveCount) off" }
            out += line + "\n"
        }

        out += "\nFans\n"
        if fans.isEmpty { out += "  none reported\n" }
        for fan in fans {
            var line = "  " + pad("Fan \(fan.index)", 8) + pad(rpm(fan.actualRPM), 10)
            if let percent = fan.percent { line += "\(Int(percent.rounded()))% · " }
            line += "target \(rpm(fan.targetRPM)) · \(fan.mode)"
            if let minimum = fan.minimumRPM, let maximum = fan.maximumRPM {
                line += " · range \(Int(minimum))–\(Int(maximum))"
            }
            out += line + "\n"
        }

        if !curve.isEmpty {
            out += "\nCurve\n"
            for state in curve {
                out += "  " + pad("Fan \(state.index)", 8)
                    + "\(celsius(state.aggregatedCelsius)) in → \(celsius(state.effectiveCelsius)) effective → "
                    + (state.stopped ? "0% · fan stopped by Pulse"
                        : state.handedToSystem ? "0% · macOS runs the fan (target \(rpm(state.targetRPM)))" : rpm(state.targetRPM)) + "\n"
            }
        }

        if let memory {
            let percent = memory.usedPercent.map { " (\(Int($0.rounded()))%)" } ?? ""
            out += "\nMemory\n"
            out += "  " + pad("Used", 8) + "\(gigabytes(memory.usedBytes)) / \(gigabytes(memory.totalBytes)) GB\(percent)"
                + " · app \(gigabytes(memory.appBytes)) · wired \(gigabytes(memory.wiredBytes))"
                + " · compressed \(gigabytes(memory.compressedBytes)) · pressure \(memory.pressure.rawValue)\n"
            out += "  " + pad("Swap", 8) + "\(gigabytes(memory.swapUsedBytes)) / \(gigabytes(memory.swapTotalBytes)) GB\n"
        }

        let draw = power.map { "\($0.name) \(String(format: "%.1f", $0.value)) \($0.unit ?? "")" }.joined(separator: " · ")
        if thermal != nil || !power.isEmpty {
            out += "\nPower\n"
            // One line: the CLI's own reading when it has one, else the daemon's.
            if let thermal {
                out += "  " + Self.thermalSummary(thermal) + "\n"
            } else if !draw.isEmpty {
                out += "  " + draw + "\n"
            }
        }

        if let battery {
            out += "\nBattery\n  " + Self.batterySummary(battery) + "\n"
        }

        if let safety {
            let hotSpot = min(safety.ceilingCelsius + FanSafetyGuard.hotSpotAllowanceCelsius, FanSafetyGuard.hotSpotHardMaximumCeilingCelsius)
            out += "\nSafety  "
            out += safety.latched ? "LATCHED — fans handed back to macOS" : "ok"
            out += " · ceiling \(celsius(safety.ceilingCelsius)) (hot-spots \(celsius(hotSpot)))\n"
            if let reason = safety.lastTripReason { out += "  last trip: \(reason)\n" }
        }

        if !conflicts.isEmpty {
            out += "\nOther fan controllers\n"
            for conflict in conflicts {
                out += "  ! \(conflict.product): \(conflict.running ? "RUNNING" : "installed, not running") (\(conflict.evidence))\n"
            }
            if conflicts.contains(where: \.running) {
                out += "  Two controllers fight over the fans: quit or uninstall the other one.\n"
            }
        }
        return out
    }
}

extension StatusReport {
    /// `pressure nominal · CPU speed 100% · system 8.1 W`
    static func thermalSummary(_ snapshot: PowerSnapshot) -> String {
        var parts = ["thermal pressure \(snapshot.thermalPressure.rawValue)"]
        if snapshot.cpu.recorded, let speed = snapshot.cpu.speedLimitPercent {
            parts.append(speed < 100 ? "CPU throttled to \(speed)%" : "CPU not throttled")
        }
        if let watts = snapshot.systemPowerWatts { parts.append("system \(String(format: "%.1f", watts)) W") }
        if let watts = snapshot.packagePowerWatts, watts > 0.05 { parts.append("adapter \(String(format: "%.1f", watts)) W") }
        return parts.joined(separator: " · ")
    }

    /// `72% · charging · limit 80 · 1h 20m to full`
    static func batterySummary(_ battery: BatteryStatusDTO) -> String {
        var parts: [String] = []
        parts.append(battery.chargePercent.map { "\($0)%" } ?? "unreadable")
        if battery.isCharging == true {
            parts.append("charging")
        } else if battery.pluggedIn == true {
            parts.append("plugged in, not charging")
        } else if battery.pluggedIn == false {
            parts.append("on battery")
        }
        if battery.upperBound < 100 { parts.append("limit \(battery.configuredLimit)") }
        if let minutes = battery.timeToFullMinutes {
            parts.append("\(hoursMinutes(minutes)) to full")
        } else if let minutes = battery.timeToEmptyMinutes {
            parts.append("\(hoursMinutes(minutes)) left")
        }
        return parts.joined(separator: " · ")
    }
}

func hoursMinutes(_ minutes: Int) -> String {
    minutes < 60 ? "\(minutes)m" : "\(minutes / 60)h \(minutes % 60)m"
}

private func gigabytes(_ bytes: Double) -> String {
    String(format: "%.1f", bytes / MemoryStatus.gigabyte)
}

func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
}

func celsius(_ value: Double) -> String {
    String(format: "%.1f °C", value)
}

func rpm(_ value: Double?) -> String {
    value.map { "\(Int($0.rounded())) RPM" } ?? "—"
}

