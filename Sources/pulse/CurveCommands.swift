import ArgumentParser
import Darwin
import Foundation
import PolicyEngine
import ProductIdentity
import SMCCore
import PulseClient
import PulseProtocol

// `pulse curve ...` and `pulse stress`.

// MARK: - pulse stress

struct StressCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stress",
        abstract: "Heat the Mac and measure how the fans respond, to tune a curve.",
        discussion: """
        Loads every CPU core and the GPU, records temperatures, the curve's input and the fan speed every 2 s, \
        then keeps recording while the Mac cools down. With several profiles, each starts once the CPU is back \
        near its starting temperature, and a table compares them. Tune with '\(ProductIdentity.cliName) curve set' \
        between runs. The profile active before is restored at the end, even after Ctrl-C. If another \
        profile takes over during the run (the app, an automation rule, another '\(ProductIdentity.cliName) profile'), \
        the test stops: its readings would no longer measure the profile under test.

        Examples:
          \(ProductIdentity.cliName) stress balanced
          \(ProductIdentity.cliName) stress silent performance --load 60 --cool 60
        """
    )

    @Argument(help: "Profiles to test, in order (a curve name or auto). Default: the active profile.")
    var profiles: [String] = []

    @Option(name: .long, help: "Seconds of load.")
    var load: Int = 120

    @Option(name: .long, help: "Seconds recorded after the load stops.")
    var cool: Int = 120

    @Option(name: .long, help: "Before each profile, seconds to wait at most for the CPU to cool to its starting temperature (0: don't wait).")
    var settle: Int = 300

    @Flag(name: .long, help: "Load the CPU only, not the GPU.")
    var cpuOnly = false

    @Option(name: .long, help: "Also write every sample to this CSV file.")
    var csv: String?

    @Flag(name: .long, help: "Print machine-readable JSON (summaries and samples) instead of the live readings.")
    var json = false

    func validate() throws {
        guard (10...3600).contains(load) else { throw ValidationError("--load must be between 10 and 3600 seconds.") }
        guard (0...3600).contains(cool) else { throw ValidationError("--cool must be between 0 and 3600 seconds.") }
        guard (0...3600).contains(settle) else { throw ValidationError("--settle must be between 0 and 3600 seconds.") }
    }

    private struct Report: Encodable {
        var profile: String
        var completed: Bool
        /// The profile that took over during the run, which stopped it.
        var profileChange: String?
        var plan: StressPlan
        var summary: StressSummary?
        var samples: [StressSample]
    }

    func run() throws {
        nonisolated(unsafe) let client = DaemonClient()
        let list = try withDaemon { try client.listFanCurves() }
        let known = ["auto"] + list.curves.map(\.spec.name)
        for profile in profiles where !known.contains(profile) {
            throw CLIError("No profile named '\(profile)'. Try one of: \(known.joined(separator: ", ")) (see '\(ProductIdentity.cliName) profile').")
        }
        let initial = try withDaemon { try client.getTelemetry() }
        let profiles = profiles.isEmpty ? [initial.profile] : profiles
        guard !initial.fans.isEmpty else { throw CLIError("This Mac has no fan: there is nothing to tune.") }

        let plan = StressPlan(loadSeconds: load, coolSeconds: cool, settleSeconds: settle, load: cpuOnly ? .cpu : .cpuAndGPU)
        let runner = StressRunner(telemetry: { try client.getTelemetry() }, activate: { try client.setFanProfile($0) },
                                  activateUnderTest: { try client.setFanProfile($0, temporary: true) },
                                  restore: { try client.endTemporaryProfile(restoring: $0) })
        // Ctrl-C stops the run; the runner then stops the load and restores the profile.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler {
            if !json { print("\nStopping…") }
            runner.cancel()
        }
        interrupt.resume()
        defer {
            interrupt.cancel()
            signal(SIGINT, SIG_DFL)
        }

        if !json {
            let kind = cpuOnly ? "CPU" : "CPU + GPU"
            print("Stress test: \(profiles.joined(separator: ", ")) · \(kind) load \(load) s, then \(cool) s cool-down")
            print("Starting CPU \(StressSample.hottestCPU(initial).map(celsius) ?? "—"). Ctrl-C stops and restores: \(initial.chosenProfileLabel).")
        }
        var midLine = false
        var restoreFailure: String?
        let results = try withDaemon {
            try runner.run(profiles: profiles, plan: plan) { event in
                if case .restoreFailed(_, let reason) = event { restoreFailure = reason }
                guard !json else { return }
                switch event {
                case .settling(_, let cpu, let target, let elapsed):
                    midLine = true
                    print("\r  cooling down before the start: CPU \(cpu.map(celsius) ?? "—"), target \(celsius(target)), \(elapsed) s…", terminator: "")
                    fflush(stdout)
                case .started(let profile, let index, let count):
                    print("\(midLine ? "\n" : "")\n\(profile)\(count > 1 ? " (\(index + 1)/\(count))" : "")")
                case .sample(_, let sample):
                    midLine = false
                    print(Self.line(sample))
                    fflush(stdout)
                case .profileChanged(let profile, let active):
                    print("\n  Stopped: the profile changed to \(active) during the run, so these readings no longer measure \(profile).")
                    print("  Something else switched it (the app, an automation rule, another \(ProductIdentity.cliName) profile).")
                case .finished, .restored, .restoreFailed:
                    break
                }
            }
        }

        if let csv {
            try StressResult.csv(results).write(toFile: csv, atomically: true, encoding: .utf8)
        }
        if json {
            if let restoreFailure {
                FileHandle.standardError.write(Data("Not restored: \(initial.chosenProfileLabel). \(restoreFailure)\n".utf8))
            }
            print(try CLIJSON.encodeString(results.map {
                Report(profile: $0.profile, completed: $0.completed, profileChange: $0.profileChange, plan: $0.plan,
                       summary: $0.summary, samples: $0.samples)
            }))
            return
        }
        if !results.isEmpty {
            print("\n" + Self.table(results), terminator: "")
        }
        print("\n" + (restoreFailure.map { "Not restored: \(initial.chosenProfileLabel). \($0)" } ?? "Restored: \(initial.chosenProfileLabel).")
              + "\(csv.map { " Samples: \($0)" } ?? "")")
    }

    static func line(_ s: StressSample) -> String {
        let curve = s.curveInput.map { input in "\(String(format: "%.1f", input)) → \(s.curveEffective.map { String(format: "%.1f °C", $0) } ?? "—")" } ?? "—"
        let fan = s.handedToSystem ? "macOS \(rpm(s.fanRPM))" : "\(s.fanPercent.map { "\(Int($0.rounded())) %" } ?? "—") \(rpm(s.fanRPM))"
        return "  " + [
            pad(String(format: "%4.0f s", s.seconds), 8),
            pad(s.phase.rawValue, 6),
            pad("CPU \(s.cpuMaximum.map(celsius) ?? "—")", 13),
            pad("GPU \(s.gpuMaximum.map(celsius) ?? "—")", 13),
            pad("curve \(curve)", 23),
            pad(fan, 18),
            s.packageWatts.map { String(format: "%.1f W", $0) } ?? "",
            s.latched ? "  SAFETY GUARD" : ""
        ].joined()
    }

    /// Metrics as rows, one column per profile.
    static func table(_ results: [StressResult]) -> String {
        let summaries = results.map(\.summary)
        func row(_ title: String, _ value: (StressSummary) -> String) -> [String] {
            [title] + summaries.map { $0.map(value) ?? "—" }
        }
        let rows: [[String]] = [
            ["Summary"] + results.map { result in
                if let change = result.profileChange { return "\(result.profile) (stopped: \(change) took over)" }
                return result.completed ? result.profile : "\(result.profile) (stopped)"
            },
            row("CPU peak") { $0.peakCPU.map(celsius) ?? "—" },
            row("CPU steady") { $0.steadyCPU.map(celsius) ?? "—" },
            row("GPU peak") { $0.peakGPU.map(celsius) ?? "—" },
            row("Fan peak") { "\(rpm($0.peakRPM))\($0.peakPercent.map { " (\(Int($0.rounded())) %)" } ?? "")" },
            row("Fan steady") { s in s.steadyRPM.map { "\(rpm($0))\(s.steadySpreadRPM.map { " ± \(Int($0.rounded()))" } ?? "")" } ?? "—" },
            row("Speeds up") { s in s.rampSeconds.map { "at \(Int($0)) s\(s.rampCPU.map { ", CPU \(celsius($0))" } ?? "")" } ?? "never" },
            row("90 % of its rise") { $0.nearPeakSeconds.map { "at \(Int($0)) s" } ?? "—" },
            row("Back to rest") { s in s.restSeconds.map { "\(Int($0)) s after" } ?? (s.returnedToRest ? "—" : "not in the cool-down") },
            row("CPU at the end") { $0.endCPU.map(celsius) ?? "—" },
            row("Power peak") { $0.peakWatts.map { String(format: "%.1f W", $0) } ?? "—" },
            row("Safety guard") { $0.tripped ? "tripped" : "ok" }
        ]
        let widths = (0..<rows[0].count).map { column in rows.map { $0[column].count }.max()! + 3 }
        return rows.map { cells in
            "  " + cells.enumerated().map { pad($0.element, widths[$0.offset]) }.joined().trimmingCharacters(in: .whitespaces)
        }.joined(separator: "\n") + "\n\n" + legend
    }

    static let legend = """
      Steady: the last 30 s of load. ± is how much the speed moves there: a large value means the fan hunts
      (more smoothing or hysteresis, or a slower fall). Speeds up: 300 RPM above the start. Back to rest: within
      100 RPM of the start.

    """
}

// MARK: - pulse curve

struct CurveCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "curve",
        abstract: "List, show, create, edit and delete fan curves.",
        discussion: "Example: \(ProductIdentity.cliName) curve show balanced",
        subcommands: [CurveList.self, CurveShow.self, CurveSet.self, CurveReset.self, CurveDelete.self]
    )
}

struct CurveList: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "Your own curves and the presets you changed ('\(ProductIdentity.cliName) profile' lists every profile).",
        discussion: "Example: \(ProductIdentity.cliName) curve list")

    @Flag(name: .long, help: "Print machine-readable JSON.")
    var json = false

    func run() throws {
        let list = Self.customOnly(try withDaemon { try DaemonClient().listFanCurves() })
        if json {
            print(try CLIJSON.encodeString(list))
            return
        }
        print(Self.renderCustom(list), terminator: "")
    }

    /// The list without the untouched presets: what the user made or changed.
    static func customOnly(_ list: FanCurveListDTO) -> FanCurveListDTO {
        FanCurveListDTO(activeProfile: list.activeProfile, curves: list.curves.filter { !$0.builtin || $0.modified }, invalid: list.invalid)
    }

    static func renderCustom(_ list: FanCurveListDTO) -> String {
        guard !list.curves.isEmpty || !list.invalid.isEmpty else {
            return "No curves of your own yet. Change a preset (\(ProductIdentity.cliName) curve set balanced --start 65) or make a new curve (\(ProductIdentity.cliName) curve set night --from balanced).\n"
        }
        return render(list, includeAuto: false)
    }

    private static func kind(_ entry: FanCurveEntryDTO) -> String {
        guard entry.builtin else { return "custom" }
        return entry.modified ? "modified" : "built-in"
    }

    /// The profiles, the active one marked (shared with `pulse profile`).
    static func render(_ list: FanCurveListDTO, includeAuto: Bool = true) -> String {
        var out = ""
        let rows = (includeAuto ? [("auto", "system", "macOS controls the fans")] : [])
            + list.curves.map { entry in
                (entry.spec.name, kind(entry), curveSummary(entry.spec))
            }
        let width = (rows.map(\.0) + list.invalid.keys).map(\.count).max().map { $0 + 2 } ?? 14
        for (name, kind, summary) in rows {
            let marker = name == list.activeProfile ? "●" : " "
            out += "\(marker) \(pad(name, width))\(pad(kind, 10))\(summary)\n"
        }
        for (name, reason) in list.invalid.sorted(by: { $0.key < $1.key }) {
            out += "! \(pad(name, width))\(pad("invalid", 10))\(reason)\n"
        }
        return out
    }
}

struct CurveShow: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Show a curve and the speed it asks for at each temperature.",
        discussion: "Example: \(ProductIdentity.cliName) curve show balanced")

    @Argument(help: "Curve name.")
    var name: String

    @Option(name: .long, help: "Fan whose RPM range is used for the preview.")
    var fan: Int = 0

    @Flag(name: .long, help: "Print machine-readable JSON.")
    var json = false

    func run() throws {
        let client = DaemonClient()
        let list = try withDaemon { try client.listFanCurves() }
        guard let entry = list.curves.first(where: { $0.spec.name == name }) else {
            throw CLIError("No curve named '\(name)'. See '\(ProductIdentity.cliName) curve list'.")
        }
        if json {
            print(try CLIJSON.encodeString(entry))
            return
        }
        print(curvePreview(entry.spec, builtin: entry.builtin, modified: entry.modified, active: list.activeProfile == name,
                           range: fanRange(client: client, index: fan)))
    }
}

struct CurveSet: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Create a curve, or change one (presets included). Options not given keep their current value.",
        discussion: """
        Shapes: \(FanCurveShapeKind.allCases.map(\.rawValue).joined(separator: ", ")).
        Speeds are percentages of each fan's range (0% = its minimum RPM).

        Examples:
          \(ProductIdentity.cliName) curve set night --shape sigmoid --start 75 --end 100 --max 60% --activate
          \(ProductIdentity.cliName) curve set balanced --start 65
          \(ProductIdentity.cliName) curve set work --from balanced --use hottest-group
          \(ProductIdentity.cliName) curve set custom --points 60:10%,80:45%,95:max --sensors 'Tp*'
        """
    )

    @Argument(help: "Curve name: lowercase letters, digits, '-' or '_'.")
    var name: String

    @Option(name: .long, help: "Start from a copy of this curve or preset.")
    var from: String?

    @Option(name: .long, help: "Display name.")
    var label: String?

    @Option(name: .long, help: "Shape type.")
    var shape: String?

    @Option(name: .long, help: "Temperature (°C) where the ramp starts.")
    var start: Double?

    @Option(name: .long, help: "Temperature (°C) where the ramp ends.")
    var end: Double?

    @Option(name: .long, help: "Speed below the ramp, e.g. 10%.")
    var min: String?

    @Option(name: .long, help: "Speed above the ramp, e.g. 100%.")
    var max: String?

    @Option(name: .long, help: "Curvature for sigmoid, exponential and logarithmic (0–30).")
    var steepness: Double?

    @Option(name: .long, help: "Number of plateaus for the steps shape.")
    var steps: Int?

    @Option(name: .long, help: "Explicit points instead of a shape: 60:10%,80:45%,95:max (speeds in %, RPM or max).")
    var points: String?

    @Option(name: .long, help: "Comma-separated sensor keys or patterns (Tp*, Tg*, …); 'all' for every sensor.")
    var sensors: String?

    @Option(name: .long, help: "What the curve follows among its sensors: hottest (the hottest sensor), hottest-group (the higher of the CPU and GPU averages) or average (the mean of the group averages).")
    var use: String?

    @Option(name: .long, help: "Cool-down hysteresis in °C.")
    var hysteresis: Double?

    @Option(name: .long, help: "Maximum speed increase per second, e.g. 8% or 400 (RPM/s).")
    var rise: String?

    @Option(name: .long, help: "Maximum speed decrease per second, e.g. 3% or 150 (RPM/s).")
    var fall: String?

    @Option(name: .long, help: "Temperature smoothing time constant in seconds (0 disables).")
    var smoothing: Double?

    @Option(name: .customLong("at-zero"), help: """
        What the fan does while the curve is at 0%: system (macOS runs it, default), minimum (hold the minimum RPM) or off (stop it — possibly harmful; needs allow_below_minimum = true under [safety]).
        """)
    var atZero: String?

    @Flag(name: .long, help: "Make it the active profile.")
    var activate = false

    @Flag(name: .long, help: "Preview without saving.")
    var dryRun = false

    func run() throws {
        let client = DaemonClient()
        let existing: [FanCurveEntryDTO]
        if dryRun, let list = try? client.listFanCurves() {
            existing = list.curves
        } else if dryRun {
            // Previewing works without the daemon, from the built-in presets.
            existing = FanCurvePresets.all.map { FanCurveEntryDTO(builtin: true, spec: $0) }
        } else {
            existing = try withDaemon { try client.listFanCurves() }.curves
        }
        let spec = try buildSpec(existing: existing)
        try spec.validate()
        if dryRun {
            print(curvePreview(spec, builtin: false, active: false, range: fanRange(client: client, index: 0)))
            return
        }
        try withDaemon { try client.upsertFanCurve(spec, activate: activate) }
        print("Saved curve '\(spec.name)'\(activate ? " and made it the active profile" : "").")
        if FanCurvePresets.named(spec.name) != nil {
            print("'\(ProductIdentity.cliName) curve reset \(spec.name)' brings the original preset back.")
        }
    }

    func buildSpec(existing: [FanCurveEntryDTO]) throws -> FanCurveSpec {
        let name = name.lowercased()
        var spec: FanCurveSpec
        if let from {
            guard let source = existing.first(where: { $0.spec.name == from.lowercased() }) else {
                throw CLIError("No curve named '\(from)' to copy.")
            }
            spec = source.spec
            spec.name = name
            spec.label = nil
        } else if let current = existing.first(where: { $0.spec.name == name }) {
            // A preset is edited in place too: `curve reset` brings the original back.
            spec = current.spec
        } else {
            spec = FanCurveSpec(name: name)
        }
        if let label {
            guard FanCurvePresets.named(name) == nil else {
                throw ValidationError("--label does not apply to '\(name)': presets keep their name.")
            }
            spec.label = label.isEmpty ? nil : label
        }

        if let points {
            guard shape == nil, start == nil, end == nil, min == nil, max == nil, steepness == nil, steps == nil else {
                throw ValidationError("--points cannot be combined with shape options.")
            }
            spec.points = try parseCurvePoints(points)
            spec.shape = nil
        } else if shape != nil || start != nil || end != nil || min != nil || max != nil || steepness != nil || steps != nil {
            let base = spec.shape
            let known = FanCurveShapeKind.allCases.map(\.rawValue).joined(separator: ", ")
            guard let kindName = shape ?? base?.kind.rawValue else {
                throw ValidationError("--shape is required (one of: \(known)).")
            }
            guard let kind = FanCurveShapeKind(rawValue: kindName.lowercased()) else {
                throw ValidationError("Unknown shape '\(kindName)' (one of: \(known)).")
            }
            guard let startValue = start ?? base?.startCelsius, let endValue = end ?? base?.endCelsius else {
                throw ValidationError("--start and --end are required for a new shape.")
            }
            let keepsSteepness = base?.kind == kind
            spec.shape = try FanCurveShape(
                kind: kind,
                startCelsius: startValue,
                endCelsius: endValue,
                minimumFraction: try min.map(parsePercent) ?? base?.minimumFraction ?? 0,
                maximumFraction: try max.map(parsePercent) ?? base?.maximumFraction ?? 1,
                steepness: steepness ?? (keepsSteepness ? base?.steepness : nil),
                stepCount: steps ?? base?.stepCount ?? 4
            )
            spec.points = []
        }

        if let sensors {
            spec.sensors = parseSensorList(sensors)
            // An average is stored as weights on the sensors: move it to the new ones.
            spec.setAggregation(spec.aggregation)
        }
        if let use {
            guard let aggregation = FanCurveAggregation(rawValue: use.lowercased()) else {
                let known = FanCurveAggregation.allCases.map(\.rawValue).joined(separator: ", ")
                throw ValidationError("--use must be one of: \(known).")
            }
            spec.setAggregation(aggregation)
        }
        if let hysteresis { spec.hysteresisCelsius = hysteresis }
        if let rise { spec.riseRate = try FanRateValue(parsing: rise) }
        if let fall { spec.fallRate = try FanRateValue(parsing: fall) }
        if let smoothing { spec.smoothingSeconds = smoothing > 0 ? smoothing : nil }
        if let atZero {
            guard let idle = FanCurveIdle(rawValue: atZero.lowercased()) else {
                throw ValidationError("--at-zero must be system, minimum or off.")
            }
            spec.idle = idle
        }
        return spec
    }
}

struct CurveDelete: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "delete", abstract: "Delete one of your curves (fans return to macOS if it was active).",
        discussion: "Example: \(ProductIdentity.cliName) curve delete night")

    @Argument(help: "Curve name.")
    var name: String

    func run() throws {
        let name = name.lowercased()
        guard FanCurvePresets.named(name) == nil else {
            throw CLIError("'\(name)' is a preset and cannot be deleted. To undo your changes: \(ProductIdentity.cliName) curve reset \(name)")
        }
        try withDaemon { try DaemonClient().deleteFanCurve(named: name) }
        print("Deleted curve '\(name)'.")
    }
}

struct CurveReset: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "reset", abstract: "Undo your changes to a preset.",
        discussion: "Example: \(ProductIdentity.cliName) curve reset balanced")

    @Argument(help: "Preset name: silent, balanced or performance.")
    var name: String

    func validate() throws {
        guard FanCurvePresets.named(name.lowercased()) != nil else {
            let known = FanCurvePresets.all.map(\.name).joined(separator: ", ")
            throw ValidationError("'\(name)' is not a preset (\(known)).")
        }
    }

    func run() throws {
        let name = name.lowercased()
        // For a preset, deleting means forgetting the user's version.
        try withDaemon { try DaemonClient().deleteFanCurve(named: name) }
        print("'\(name)' is back to the original preset.")
    }
}

// MARK: - Conflicts

/// Printed after `service install`: another controller would fight the new daemon.
func printFanControlConflictWarning(_ conflicts: [FanControlConflict] = FanControlConflicts.detect()) {
    guard !conflicts.isEmpty else { return }
    print("\nOther fan controllers found — two controllers fight over the fans:")
    for conflict in conflicts {
        print("  ! \(conflict.product): \(conflict.running ? "RUNNING" : "installed") (\(conflict.evidence))")
    }
    print("Quit or uninstall them before using \(ProductIdentity.cliName) profiles.")
}

// MARK: - LaunchDaemon reload

/// `launchctl bootout` returns before the job has fully stopped; bootstrapping
/// right away then fails ("service already loaded" / I/O error 5) and a
/// reinstall left the daemon unloaded. Wait for the old job to disappear, then
/// bootstrap with a few retries.
func reloadLaunchDaemon(
    label: String,
    plistPath: String,
    launchctl: (_ arguments: [String]) -> (status: Int32, output: String) = runLaunchctl,
    sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
) throws {
    let service = "system/\(label)"
    if launchctl(["print", service]).status == 0 {
        _ = launchctl(["bootout", service])
        for _ in 0..<50 where launchctl(["print", service]).status == 0 {
            sleep(0.2)
        }
    }
    var lastOutput = ""
    for attempt in 0..<5 {
        let result = launchctl(["bootstrap", "system", plistPath])
        if result.status == 0 { return }
        lastOutput = result.output
        // Already loaded counts as success (e.g. launchd raced us and reloaded it).
        if launchctl(["print", service]).status == 0 { return }
        if attempt < 4 { sleep(0.5) }
    }
    throw CLIError("launchctl bootstrap failed: \(lastOutput.trimmingCharacters(in: .whitespacesAndNewlines))")
}

private func runLaunchctl(_ arguments: [String]) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        return (-1, String(describing: error))
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
}

// MARK: - Parsing (internal for tests)

/// `60:10%,80:45%,95:max` → points. Speeds accept %, RPM or max.
func parseCurvePoints(_ text: String) throws -> [FanCurveSpecPoint] {
    try text.split(separator: ",").map { item in
        let parts = item.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let celsius = Double(parts[0]) else {
            throw ValidationError("Invalid point '\(item)': expected temperature:speed, e.g. 80:45%.")
        }
        do {
            return FanCurveSpecPoint(celsius, try FanSpeedValue(parsing: parts[1]))
        } catch {
            throw ValidationError("Invalid point '\(item)': \(error)")
        }
    }
}

/// `40%`, `40` or `max` → fraction of the fan range.
func parsePercent(_ text: String) throws -> Double {
    let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
    if trimmed == "max" { return 1 }
    let number = trimmed.hasSuffix("%") ? String(trimmed.dropLast()) : trimmed
    guard let value = Double(number.trimmingCharacters(in: .whitespaces)), value.isFinite, (0...100).contains(value) else {
        throw ValidationError("'\(text)' must be a percentage between 0% and 100%.")
    }
    return value / 100
}

/// `Tp*, Tg0P` → patterns; `all` or empty → every sensor.
func parseSensorList(_ text: String) -> [String] {
    let items = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    return items.count == 1 && items[0].lowercased() == "all" ? [] : items
}

// MARK: - Rendering

func curveSummary(_ spec: FanCurveSpec) -> String {
    var parts: [String] = []
    if let label = spec.label { parts.append(label) }
    if let shape = spec.shape {
        var text = "\(shape.kind.rawValue) \(number(shape.startCelsius))–\(number(shape.endCelsius)) °C, "
            + "\(percentText(shape.minimumFraction))→\(percentText(shape.maximumFraction))"
        switch shape.kind {
        case .sigmoid, .exponential, .logarithmic: text += ", steepness \(number(shape.steepness))"
        case .steps: text += ", \(shape.stepCount) steps"
        case .linear: break
        }
        parts.append(text)
    } else {
        parts.append(spec.points.sorted { $0.celsius < $1.celsius }.map { "\(number($0.celsius))°:\($0.speed.configString)" }.joined(separator: " "))
    }
    parts.append((spec.sensors.isEmpty ? "all sensors" : spec.sensors.joined(separator: ",")) + ", \(aggregationText(spec))")
    return parts.joined(separator: " · ")
}

func curvePreview(_ spec: FanCurveSpec, builtin: Bool, modified: Bool = false, active: Bool, range: FanSpeedRange) -> String {
    var out = "\(spec.name)\(modified ? " (built-in, modified)" : builtin ? " (built-in)" : "")\(active ? " — active" : "")\n"
    out += "  \(curveSummary(spec))\n"
    var tuning = ["hysteresis \(number(spec.hysteresisCelsius)) °C"]
    if let rise = spec.riseRate { tuning.append("rise \(rise.configString)/s") }
    if let fall = spec.fallRate { tuning.append("fall \(fall.configString)/s") }
    tuning.append(spec.smoothingSeconds.map { "smoothing \(number($0)) s" } ?? "no smoothing")
    if spec.reachesZero { tuning.append("at 0%: \(idleText(spec.idle))") }
    out += "  \(tuning.joined(separator: " · "))\n\n"

    guard let curve = try? spec.resolve(for: range) else {
        return out + "  (curve does not resolve: check its points)\n"
    }
    let lower = (curve.points.first?.temperatureCelsius ?? 40) - 10
    let upper = (curve.points.last?.temperatureCelsius ?? 100) + 5
    let from = (lower / 5).rounded(.down) * 5
    let to = (upper / 5).rounded(.up) * 5
    out += "  Fan range \(Int(range.minimumRPM))–\(Int(range.maximumRPM)) RPM\n"
    out += "     °C      %      RPM\n"
    var handsOff = false
    for celsius in stride(from: from, through: to, by: 5) {
        let target = FanCurveEngine.interpolate(points: curve.points, temperature: celsius)
        let clamped = Swift.min(range.maximumRPM, Swift.max(range.minimumRPM, target))
        let fraction = range.fraction(forRPM: clamped)
        let bar = String(repeating: "█", count: Int((fraction * 24).rounded()))
        if spec.idle != .minimum, FanCurveHandoff.releasesToSystem(targetRPM: clamped, range: range) {
            handsOff = true
            out += String(format: "  %5.0f  %4.0f%%  ", celsius, fraction * 100) + (spec.idle == .off ? "    off" : "  macOS") + "\n"
        } else {
            out += String(format: "  %5.0f  %4.0f%%  %7.0f  ", celsius, fraction * 100, clamped) + bar + "\n"
        }
    }
    if handsOff {
        let delay = Int(FanCurveHandoff.releaseDelaySeconds)
        switch spec.idle {
        case .system:
            out += "\n  At 0% the fan goes back to macOS after \(delay) s: it may stop it, or spin it faster.\n"
        case .off:
            out += "\n  At 0% Pulse stops the fan after \(delay) s, and restarts it above \(Int(FanCurveHandoff.stopChipLimitCelsius)) °C (CPU/GPU) "
                + "or \(Int(FanCurveHandoff.stopOtherLimitCelsius)) °C (other sensors).\n"
                + "  Warning: forcing a fan to stop may harm your Mac; needs allow_below_minimum = true under [safety].\n"
        case .minimum:
            break
        }
    }
    return out
}

private func aggregationText(_ spec: FanCurveSpec) -> String {
    switch spec.aggregation {
    case .hottest: return "hottest sensor"
    case .hottestGroup: return "hottest group"
    case .average: return Set(spec.weights.values).count > 1 ? "weighted average" : "average"
    }
}

func idleText(_ idle: FanCurveIdle) -> String {
    switch idle {
    case .system: return "macOS runs the fan"
    case .minimum: return "minimum speed"
    case .off: return "fan stopped (experimental)"
    }
}

private func percentText(_ fraction: Double) -> String {
    "\(number(fraction * 100))%"
}

private func number(_ value: Double) -> String {
    let rounded = (value * 10).rounded() / 10
    return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
}

/// Range of a fan for previews: daemon telemetry, else a direct read, else a typical range.
private func fanRange(client: DaemonClient, index: Int) -> FanSpeedRange {
    if let fan = (try? client.getTelemetry())?.fans.first(where: { $0.index == index }),
       let minimum = fan.minimumRPM, let maximum = fan.maximumRPM {
        return FanSpeedRange(minimumRPM: minimum, maximumRPM: maximum)
    }
    if let connection = try? SMCConnection(),
       let fan = SensorReader(backend: connection).snapshot().fans.first(where: { $0.index == index }),
       let minimum = fan.minimumRPM, let maximum = fan.maximumRPM {
        return FanSpeedRange(minimumRPM: minimum, maximumRPM: maximum)
    }
    return FanSpeedRange(minimumRPM: 1000, maximumRPM: 5000)
}
