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
            print(collect().lines(style: .forTerminal()).joined(separator: "\n"))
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

    /// Seconds to wait before the next frame: until just after the daemon's
    /// next read (the same sample the app shows), else its sampling interval.
    static func delay(samplingInterval: Int?, nextSampleAt: Date? = nil, now: Date = Date()) -> TimeInterval {
        TelemetryDTO.pollDelay(nextSampleAt: nextSampleAt, samplingInterval: samplingInterval, now: now,
                               fallback: TimeInterval(fallbackSeconds))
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
            fputs(frame(report.lines(style: .forTerminal())), stdout)
            fflush(stdout)
            Thread.sleep(forTimeInterval: delay(samplingInterval: report.samplingInterval, nextSampleAt: report.nextSampleAt))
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
    /// The daemon's sample behind this report (the app shows the same one); nil without a daemon.
    var sampleID: UInt64?
    /// When the daemon reads the sensors next.
    var nextSampleAt: Date?
    /// System power (PSTR, else the SoC package), from the daemon's sample when it runs.
    var powerWatts: Double?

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
            report.powerWatts = telemetry.powerWatts ?? thermal?.systemPowerWatts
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
            report.powerWatts = thermal?.systemPowerWatts
            return report
        }
    }

    init(telemetry: TelemetryDTO, daemon: DaemonState, conflicts: [FanControlConflict]) {
        self.init(
            timestamp: telemetry.timestamp, daemon: daemon, profile: telemetry.profile,
            temperatures: telemetry.temperatures, fans: telemetry.fans, curve: telemetry.curve,
            power: telemetry.power, safety: telemetry.safety, conflicts: conflicts,
            memory: telemetry.memory ?? MemoryStatus.current(), smoothedGroups: telemetry.smoothedGroups
        )
        samplingInterval = telemetry.currentSamplingInterval
        sampleID = telemetry.sampleID
        nextSampleAt = telemetry.nextSampleAt
        pausedProfile = telemetry.fanLease?.pausedProfile
        followsApp = telemetry.fanLease?.followsApp
    }

    init(
        timestamp: Date, daemon: DaemonState, profile: String?, temperatures: [TemperatureDTO],
        fans: [FanStatusDTO], curve: [FanCurveStateDTO], power: [PowerReadingDTO],
        safety: SafetyStateDTO?, conflicts: [FanControlConflict], memory: MemoryStatus? = MemoryStatus.current(),
        smoothedGroups: [SmoothedGroupDTO]? = nil
    ) {
        self.timestamp = timestamp
        self.daemon = daemon
        self.profile = profile
        self.temperatures = temperatures
        self.groups = TemperatureGroupSummary.summarize(temperatures, smoothed: smoothedGroups)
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

    /// Plain text, no colours: for pipes, files and tests.
    var humanDescription: String { lines.joined(separator: "\n") + "\n" }

    /// The screen, one string per line: a pure function of this snapshot (what `--watch` redraws).
    var lines: [String] { lines(style: .plain) }

    func lines(style: StatusStyle) -> [String] {
        var text = render(style)
        if text.hasSuffix("\n") { text.removeLast() }
        return text.components(separatedBy: "\n")
    }

    /// `6.4 W`, `23 W`: the menu bar's steps.
    static func watts(_ value: Double) -> String {
        let rounded = ReadingRounding.watts(value)
        return rounded < 10 ? String(format: "%.1f W", rounded) : "\(Int(rounded)) W"
    }

    /// Column where values start, after a two-space indent and the row label.
    private static let labelWidth = 9

    private func render(_ style: StatusStyle) -> String {
        let paint = style.paint
        var out = ""
        func row(_ label: String, _ value: String) {
            out += "  " + paint.bold(pad(label, Self.labelWidth)) + value + "\n"
        }
        func detail(_ text: String) {
            out += "  " + String(repeating: " ", count: Self.labelWidth) + paint.dim(text) + "\n"
        }
        func section(_ title: String) {
            out += "\n" + paint.title(title) + "\n"
        }

        // Header: the service, the profile, the pace.
        var header = paint.bold("Pulse")
        if daemon.running {
            header += "  " + paint.green("●") + " service \(daemon.version ?? "?")"
        } else {
            header += "  " + paint.yellow("●") + " service not running " + paint.dim("(read only)")
        }
        if let profile {
            header += paint.dim("  ·  ") + "profile " + paint.bold(profile)
            if let pausedProfile { header += paint.dim(" (\(pausedProfile) paused: Pulse is closed)") }
        }
        if let samplingInterval { header += paint.dim("  ·  every \(samplingInterval) s") }
        out += header + "\n"
        if !daemon.running, let message = daemon.message { out += paint.dim(message) + "\n" }
        if let followsApp {
            out += paint.dim(followsApp
                ? "Curves pause when Pulse quits · '\(ProductIdentity.cliName) config follow-app off' keeps them running"
                : "Curves keep running when Pulse is closed") + "\n"
        }

        // Temperatures: a bar for the average, from 20 °C to the safety ceiling.
        let ceiling = safety?.ceilingCelsius ?? FanSafetyGuard.defaultCeilingCelsius
        section("Temperatures")
        if groups.isEmpty { detail("none readable") }
        for group in groups {
            let sensors = "\(group.count) sensor\(group.count == 1 ? "" : "s")"
                + (group.inactiveCount > 0 && group.averageCelsius != nil ? ", \(group.inactiveCount) off" : "")
            guard let average = group.averageCelsius, let maximum = group.maximumCelsius else {
                // Same columns as a live row: the empty track, "off", then the sensor count.
                row(group.label, paint.bar(0, width: style.barWidth, level: .ok) + " "
                    + paint.dim(pad(leftPad("off", 6), 8 + 4 + 7 + 6) + sensors))
                continue
            }
            let level = TemperatureLevel(celsius: maximum, ceiling: ceiling)
            let fraction = (average - 20) / max(ceiling - 20, 1)
            row(group.label,
                paint.bar(fraction, width: style.barWidth, level: level) + " "
                    + paint.level(level, pad(leftPad(degrees(average), 6), 8))
                    + "max " + paint.level(level, pad(degrees(maximum), 7))
                    + paint.dim(pad(group.hottestKey ?? "", 6) + sensors))
        }

        // Fans: speed within the fan's range, then what drives it.
        section("Fans")
        if fans.isEmpty { detail("none reported") }
        for fan in fans {
            var value = paint.bar((fan.percent ?? 0) / 100, width: style.barWidth, level: .fan) + " "
            value += paint.cyan(pad(leftPad(fan.percent.map { "\(Int($0.rounded()))%" } ?? "—", 6), 8))
            value += pad(fanRPM(fan.actualRPM), 11) + paint.dim("→ \(fanRPM(fan.targetRPM)) · \(fan.mode)")
            row("Fan \(fan.index)", value)
            if let state = curve.first(where: { $0.index == fan.index }) {
                let outcome = state.stopped ? "stopped by Pulse"
                    : state.handedToSystem ? "macOS runs the fan" : "curve asks \(fanRPM(state.targetRPM))"
                detail("curve: \(degrees(state.aggregatedCelsius)) in, \(degrees(state.effectiveCelsius)) smoothed → \(outcome)")
            }
            if let minimum = fan.minimumRPM, let maximum = fan.maximumRPM, curve.isEmpty {
                detail("range \(Int(minimum))–\(Int(maximum)) RPM")
            }
        }

        // The rest of the machine: memory, power, battery.
        section("System")
        if let memory {
            let percent = memory.usedPercent ?? 0
            let level: TemperatureLevel = memory.pressure == .normal ? (percent < 85 ? .ok : .warm) : memory.pressure == .warning ? .warm : .hot
            row("Memory",
                paint.bar(percent / 100, width: style.barWidth, level: level) + " "
                    + paint.level(level, pad(leftPad("\(Int(percent.rounded()))%", 6), 8))
                    + "\(gigabytes(memory.usedBytes)) / \(gigabytes(memory.totalBytes)) GB"
                    + paint.dim(" · pressure \(memory.pressure.rawValue)"))
            detail("app \(gigabytes(memory.appBytes)) · wired \(gigabytes(memory.wiredBytes)) · compressed \(gigabytes(memory.compressedBytes)) · swap \(gigabytes(memory.swapUsedBytes)) / \(gigabytes(memory.swapTotalBytes)) GB")
        }
        if let thermal {
            let level: TemperatureLevel = switch thermal.thermalPressure {
            case .nominal, .unknown: .ok
            case .fair: .warm
            case .serious, .critical: .hot
            }
            var value = ""
            if let watts = powerWatts ?? thermal.systemPowerWatts { value += Self.watts(watts) + paint.dim(" · ") }
            value += "thermal pressure " + paint.level(level, thermal.thermalPressure.rawValue)
            if thermal.cpu.recorded, let speed = thermal.cpu.speedLimitPercent, speed < 100 {
                value += paint.dim(" · ") + paint.red("CPU throttled to \(speed)%")
            }
            row("Power", value)
        } else if !power.isEmpty {
            row("Power", power.map { "\($0.name) \(String(format: "%.1f", $0.value)) \($0.unit ?? "")" }.joined(separator: " · "))
        }
        if let battery, let charge = battery.chargePercent {
            let level: TemperatureLevel = charge > 40 ? .ok : charge > 15 ? .warm : .hot
            var parts: [String] = []
            if battery.isCharging == true {
                parts.append("charging")
            } else if battery.pluggedIn == true {
                parts.append("plugged in, not charging")
            } else if battery.pluggedIn == false {
                parts.append("on battery")
            }
            if battery.upperBound < 100 {
                parts.append("limit \(battery.configuredLimit)")
            } else if let system = battery.systemChargeLimit {
                parts.append("limit \(system)% (macOS)")
            }
            if let minutes = battery.timeToFullMinutes {
                parts.append("\(hoursMinutes(minutes)) to full")
            } else if let minutes = battery.timeToEmptyMinutes {
                parts.append("\(hoursMinutes(minutes)) left")
            }
            row("Battery",
                paint.bar(Double(charge) / 100, width: style.barWidth, level: level) + " "
                    + paint.level(level, pad(leftPad("\(charge)%", 6), 8)) + parts.joined(separator: " · "))
        }

        // Safety last: what protects the Mac, and anything fighting over the fans.
        out += "\n"
        if let safety {
            let hotSpot = min(safety.ceilingCelsius + FanSafetyGuard.hotSpotAllowanceCelsius, FanSafetyGuard.hotSpotHardMaximumCeilingCelsius)
            let state = safety.latched
                ? paint.red("● latched") + " · fans handed back to macOS"
                : paint.green("● ok")
            row("Safety", state + paint.dim(" · ceiling \(degrees(safety.ceilingCelsius)), hot spots \(degrees(hotSpot))"))
            if let reason = safety.lastTripReason { detail("last trip: \(reason)") }
        }
        for conflict in conflicts {
            row(conflict.running ? "Conflict" : "Note",
                paint.yellow("! ") + "\(conflict.product) " + (conflict.running ? paint.red("is running") : "is installed, not running")
                    + paint.dim(" (\(conflict.evidence))"))
        }
        if conflicts.contains(where: \.running) {
            detail("Two controllers fight over the fans: quit or uninstall the other one.")
        }
        if out.hasSuffix("\n\n") { out.removeLast() }
        return out
    }
}

/// How `pulse status` draws: colours only on a terminal that wants them
/// (`NO_COLOR` and `TERM=dumb` turn them off), bars sized to the window.
struct StatusStyle: Equatable {
    var color: Bool
    var barWidth: Int

    static let plain = StatusStyle(color: false, barWidth: 20)

    static func forTerminal(environment: [String: String] = ProcessInfo.processInfo.environment) -> StatusStyle {
        let isTerminal = isatty(STDOUT_FILENO) == 1
        let color = isTerminal && environment["NO_COLOR"] == nil && environment["TERM"] != "dumb"
        var size = winsize()
        let columns = ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0 ? Int(size.ws_col) : 100
        return StatusStyle(color: color, barWidth: barWidth(columns: columns))
    }

    /// The rows need about 60 columns besides the bar.
    static func barWidth(columns: Int) -> Int {
        min(max(columns - 62, 8), 24)
    }

    var paint: Paint { Paint(enabled: color) }
}

/// Green, amber or red, from how close a reading is to its limit.
enum TemperatureLevel {
    case ok, warm, hot, fan

    /// Amber within 30 °C of the safety ceiling, red within 10 °C.
    init(celsius: Double, ceiling: Double) {
        self = celsius >= ceiling - 10 ? .hot : celsius >= ceiling - 30 ? .warm : .ok
    }
}

/// ANSI styling that disappears when colours are off.
struct Paint {
    var enabled: Bool

    private func wrap(_ code: String, _ text: String) -> String {
        enabled && !text.isEmpty ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    func bold(_ text: String) -> String { wrap("1", text) }
    func dim(_ text: String) -> String { wrap("2", text) }
    func green(_ text: String) -> String { wrap("32", text) }
    func yellow(_ text: String) -> String { wrap("33", text) }
    func red(_ text: String) -> String { wrap("31", text) }
    func cyan(_ text: String) -> String { wrap("36", text) }
    /// Section titles: bold, and blue when colours are on.
    func title(_ text: String) -> String { wrap("1;34", text) }

    func level(_ level: TemperatureLevel, _ text: String) -> String {
        switch level {
        case .ok: green(text)
        case .warm: yellow(text)
        case .hot: red(text)
        case .fan: cyan(text)
        }
    }

    /// `██████░░░░`: the filled part in the level's colour, the rest dimmed.
    func bar(_ fraction: Double, width: Int, level: TemperatureLevel) -> String {
        let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        let filled = Int((clamped * Double(width)).rounded())
        return self.level(level, String(repeating: "█", count: filled))
            + dim(String(repeating: "░", count: width - filled))
    }
}

private func leftPad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
}

/// `57 °C`: whole degrees read better at a glance than tenths.
private func degrees(_ value: Double) -> String {
    "\(Int(ReadingRounding.celsius(value))) °C"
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

/// To the nearest 10 RPM, as the menu bar: the last digit is noise.
private func fanRPM(_ value: Double?) -> String {
    rpm(value.map(ReadingRounding.rpm))
}

