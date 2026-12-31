import Foundation
import OSLog
import PolicyEngine
import ProductIdentity
import SMCCore
import TOMLKit

private let logger = Logger(subsystem: ProductIdentity.logSubsystem, category: "daemon")

// MARK: - Config structs

struct DaemonConfig: Codable, Equatable, Sendable {
    var battery: BatteryConfig
    var fan: FanConfig
    var safety: SafetyConfig
    var update: UpdateConfig

    init(
        battery: BatteryConfig = BatteryConfig(),
        fan: FanConfig = FanConfig(),
        safety: SafetyConfig = SafetyConfig(),
        update: UpdateConfig = UpdateConfig()
    ) {
        self.battery = battery
        self.fan = fan
        self.safety = safety
        self.update = update
    }

    enum CodingKeys: String, CodingKey {
        case battery, fan, safety, update
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        battery = try container.decodeIfPresent(BatteryConfig.self, forKey: .battery) ?? BatteryConfig()
        fan = try container.decodeIfPresent(FanConfig.self, forKey: .fan) ?? FanConfig()
        safety = try container.decodeIfPresent(SafetyConfig.self, forKey: .safety) ?? SafetyConfig()
        update = try container.decodeIfPresent(UpdateConfig.self, forKey: .update) ?? UpdateConfig()
    }
}

struct UpdateConfig: Codable, Equatable, Sendable {
    /// When true, the daemon contacts the GitHub releases API once a day to learn the
    /// latest version, surfaced as a hint in the CLI. Set to false for a fully offline
    /// daemon.
    var check: Bool

    init(check: Bool = true) {
        self.check = check
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        check = try container.decodeIfPresent(Bool.self, forKey: .check) ?? true
    }
}

struct BatteryConfig: Codable, Equatable, Sendable {
    var limit: String
    var sleep_policy: String
    var magsafe_led: Bool
    /// When true, maintain actively discharges down to the band by cutting
    /// adapter power while above the upper bound (unreliable in clamshell mode).
    var force_discharge: Bool

    init(limit: String = "100", sleep_policy: String = "strict", magsafe_led: Bool = true, force_discharge: Bool = false) {
        self.limit = limit
        self.sleep_policy = sleep_policy
        self.magsafe_led = magsafe_led
        self.force_discharge = force_discharge
    }

    // Defensive decoding: missing keys fall back to defaults. Synthesized decoding
    // would reject any hand-edited (or older-version) config and silently reset
    // EVERYTHING to defaults via DaemonConfig.load's catch — losing the user's policy.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        limit = try container.decodeIfPresent(String.self, forKey: .limit) ?? "100"
        sleep_policy = try container.decodeIfPresent(String.self, forKey: .sleep_policy) ?? "strict"
        magsafe_led = try container.decodeIfPresent(Bool.self, forKey: .magsafe_led) ?? true
        force_discharge = try container.decodeIfPresent(Bool.self, forKey: .force_discharge) ?? false
    }
}

struct FanConfig: Codable, Equatable, Sendable {
    var profile: String
    var curves: [FanCurveConfig]
    /// Seconds between sensor reads (Pulse): 1 to 5. Longer saves energy, shorter
    /// reacts faster. The safety guard samples every second near the ceiling.
    var interval: Int
    /// Interval while on battery (Pulse); nil uses `interval` everywhere.
    var battery_interval: Int?
    /// Pulse: curves run only while the app holds a fan lease. Set by the app
    /// (unless "Keep curves running when Pulse is closed" is on); false, the
    /// default, keeps smctl's behaviour for CLI-only setups.
    var follow_app: Bool
    /// Pulse: the profile a stress test replaced while its profile under test
    /// is saved; put back at start if the run never restored it (crash).
    var restore_profile: String?

    init(profile: String = "auto", curves: [FanCurveConfig] = [], interval: Int = PulseDaemon.defaultSamplingInterval,
         battery_interval: Int? = nil, follow_app: Bool = false, restore_profile: String? = nil) {
        self.profile = profile
        self.curves = curves
        self.interval = PulseDaemon.clampedSamplingInterval(interval)
        self.battery_interval = battery_interval.map(PulseDaemon.clampedSamplingInterval)
        self.follow_app = follow_app
        self.restore_profile = restore_profile
    }

    // Defensive decoding — see BatteryConfig. The config file written by the daemon
    // itself omits `curves` when none are defined; synthesized decoding choked on
    // that and reset the whole config on every daemon restart.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profile = try container.decodeIfPresent(String.self, forKey: .profile) ?? "auto"
        curves = try container.decodeIfPresent([FanCurveConfig].self, forKey: .curves) ?? []
        interval = PulseDaemon.clampedSamplingInterval(
            try container.decodeLenientDoubleIfPresent(forKey: .interval) ?? Double(PulseDaemon.defaultSamplingInterval)
        )
        battery_interval = (try container.decodeLenientDoubleIfPresent(forKey: .battery_interval))
            .map(PulseDaemon.clampedSamplingInterval)
        follow_app = try container.decodeIfPresent(Bool.self, forKey: .follow_app) ?? false
        restore_profile = try container.decodeIfPresent(String.self, forKey: .restore_profile)
    }
}

struct FanCurveConfig: Codable, Equatable, Sendable {
    var name: String
    var sensors: [String]
    var points: [[FanPointValue]]
    var hysteresis: Double
    var slew_rate: FanRateValue?
    var fall_slew_rate: FanRateValue?
    var weights: [String: Double]?
    // Pulse extensions (see FanCurveConfig+Spec.swift); all optional.
    var label: String?
    var shape: FanShapeConfig?
    var smoothing: Double?
    /// "system" (default), "minimum" or "off"; see FanCurveIdle.
    var idle: String?
    /// "hottest", "hottest-group" or "average"; absent, the weights decide
    /// (see FanCurveAggregation.implied).
    var aggregation: String?

    init(
        name: String,
        sensors: [String] = [],
        points: [[FanPointValue]],
        hysteresis: Double = 0,
        slew_rate: FanRateValue? = nil,
        fall_slew_rate: FanRateValue? = nil,
        weights: [String: Double]? = nil,
        label: String? = nil,
        shape: FanShapeConfig? = nil,
        smoothing: Double? = nil,
        idle: String? = nil,
        aggregation: String? = nil
    ) {
        self.name = name
        self.sensors = sensors
        self.points = points
        self.hysteresis = hysteresis
        self.slew_rate = slew_rate
        self.fall_slew_rate = fall_slew_rate
        self.weights = weights
        self.label = label
        self.shape = shape
        self.smoothing = smoothing
        self.idle = idle
        self.aggregation = aggregation
    }

    enum CodingKeys: String, CodingKey {
        case name, sensors, points, hysteresis, slew_rate, fall_slew_rate, weights
        case label, shape, smoothing, idle, aggregation
    }

    // Custom decoding so optional numeric tuning fields default rather than throwing
    // keyNotFound and accept TOML integers — see decodeLenientDoubleIfPresent (#9).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        sensors = try container.decodeIfPresent([String].self, forKey: .sensors) ?? []
        // A shape-based curve has no points.
        points = try container.decodeIfPresent([[FanPointValue]].self, forKey: .points) ?? []
        hysteresis = try container.decodeLenientDoubleIfPresent(forKey: .hysteresis) ?? 0
        slew_rate = try container.decodeIfPresent(FanRateValue.self, forKey: .slew_rate)
        fall_slew_rate = try container.decodeIfPresent(FanRateValue.self, forKey: .fall_slew_rate)
        weights = try container.decodeLenientDoubleDictionaryIfPresent(forKey: .weights)
        label = try container.decodeIfPresent(String.self, forKey: .label)
        shape = try container.decodeIfPresent(FanShapeConfig.self, forKey: .shape)
        smoothing = try container.decodeLenientDoubleIfPresent(forKey: .smoothing)
        idle = try container.decodeIfPresent(String.self, forKey: .idle)
        aggregation = try container.decodeIfPresent(String.self, forKey: .aggregation)
    }
}

enum FanPointValue: Codable, Equatable, Sendable {
    case number(Double)
    case maximum
    case percent(Double)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Double.self) {
            self = .number(number)
            return
        }
        // TOML keeps integers and floats as distinct types, so `[50, "max"]` decodes
        // the 50 as Int, not Double. Accept it as a number instead of falling through
        // to the String branch and rejecting the whole curve.
        if let integer = try? container.decode(Int.self) {
            self = .number(Double(integer))
            return
        }
        let string = try container.decode(String.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if string == "max" {
            self = .maximum
            return
        }
        if string.hasSuffix("%"), let value = Double(string.dropLast().trimmingCharacters(in: .whitespaces)) {
            self = .percent(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Fan point values must be numbers, percentages like '40%', or 'max'.")
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let value):
            try container.encode(value)
        case .maximum:
            try container.encode("max")
        case .percent(let value):
            try container.encode("\(FanSpeedValue.percent(value).configString)")
        }
    }
}

/// TOML keeps integers and floats as distinct types. A hand-written `100` for a
/// Double config field would otherwise throw a type mismatch and — via DaemonConfig.load's
/// catch — silently reset the entire config to defaults (issue #9). Accept integers
/// as Doubles; a genuinely wrong type still surfaces as a decoding error.
extension KeyedDecodingContainer {
    func decodeLenientDoubleIfPresent(forKey key: Key) throws -> Double? {
        guard contains(key) else { return nil }
        if let value = try? decode(Double.self, forKey: key) { return value }
        if let integer = try? decode(Int.self, forKey: key) { return Double(integer) }
        return try decode(Double.self, forKey: key)
    }

    /// Same integer leniency for a `[String: Double]` field (fan curve weights):
    /// `weights = { cpu = 2 }` decodes the values as Int and would otherwise throw,
    /// discarding the whole config.
    func decodeLenientDoubleDictionaryIfPresent(forKey key: Key) throws -> [String: Double]? {
        guard contains(key) else { return nil }
        if let value = try? decode([String: Double].self, forKey: key) { return value }
        if let integers = try? decode([String: Int].self, forKey: key) { return integers.mapValues(Double.init) }
        // Mixed integer/float entries: decode value-by-value (a wrong type still throws).
        let nested = try nestedContainer(keyedBy: LenientDictKey.self, forKey: key)
        var result: [String: Double] = [:]
        for entry in nested.allKeys {
            result[entry.stringValue] = try nested.decodeLenientDoubleIfPresent(forKey: entry)
        }
        return result
    }
}

private struct LenientDictKey: CodingKey {
    var stringValue: String
    var intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
}

struct SafetyConfig: Codable, Equatable, Sendable {
    var temp_ceiling: Double
    /// Advanced opt-in: allows `fan set --force` to target below the fan's reported
    /// minimum RPM (e.g. full fan stop). Off by default; the flag alone is not enough.
    var allow_below_minimum: Bool

    init(temp_ceiling: Double = FanSafetyGuard.defaultCeilingCelsius, allow_below_minimum: Bool = false) {
        self.temp_ceiling = temp_ceiling
        self.allow_below_minimum = allow_below_minimum
    }

    // Defensive decoding — see BatteryConfig.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        temp_ceiling = try container.decodeLenientDoubleIfPresent(forKey: .temp_ceiling)
            ?? FanSafetyGuard.defaultCeilingCelsius
        allow_below_minimum = try container.decodeIfPresent(Bool.self, forKey: .allow_below_minimum) ?? false
    }
}

// MARK: - Curve shape

/// TOML form of a `FanCurveShape`:
/// `shape = { type = "sigmoid", start = 70, end = 100, min = "0%", max = "100%", steepness = 8, steps = 4 }`.
/// `min`/`max` are percentages of the fan range; bare numbers are read as percent,
/// "max" as 100%.
struct FanShapeConfig: Codable, Equatable, Sendable {
    var type: String
    var start: Double
    var end: Double
    var min: FanSpeedValue?
    var max: FanSpeedValue?
    var steepness: Double?
    var steps: Int?

    enum CodingKeys: String, CodingKey {
        case type, start, end, min, max, steepness, steps
    }

    init(shape: FanCurveShape) {
        type = shape.kind.rawValue
        start = shape.startCelsius
        end = shape.endCelsius
        min = .percent(Self.percent(shape.minimumFraction))
        max = .percent(Self.percent(shape.maximumFraction))
        steepness = shape.kind == .linear || shape.kind == .steps ? nil : shape.steepness
        steps = shape.kind == .steps ? shape.stepCount : nil
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        guard let start = try container.decodeLenientDoubleIfPresent(forKey: .start),
              let end = try container.decodeLenientDoubleIfPresent(forKey: .end) else {
            throw DecodingError.keyNotFound(CodingKeys.start, .init(codingPath: container.codingPath, debugDescription: "shape needs start and end temperatures"))
        }
        self.start = start
        self.end = end
        min = try container.decodeIfPresent(FanSpeedValue.self, forKey: .min)
        max = try container.decodeIfPresent(FanSpeedValue.self, forKey: .max)
        steepness = try container.decodeLenientDoubleIfPresent(forKey: .steepness)
        steps = try container.decodeIfPresent(Int.self, forKey: .steps)
    }

    func shape() throws -> FanCurveShape {
        guard let kind = FanCurveShapeKind(rawValue: type.lowercased()) else {
            let known = FanCurveShapeKind.allCases.map(\.rawValue).joined(separator: ", ")
            throw PolicyError.invalidFanCurve("unknown shape type '\(type)' (expected one of: \(known))")
        }
        return try FanCurveShape(
            kind: kind,
            startCelsius: start,
            endCelsius: end,
            minimumFraction: Self.fraction(min, default: 0),
            maximumFraction: Self.fraction(max, default: 1),
            steepness: steepness,
            stepCount: steps ?? 4
        )
    }

    /// Fraction → percent without binary noise (0.29 * 100 = 28.999999999999996).
    private static func percent(_ fraction: Double) -> Double {
        (fraction * 100 * 1e6).rounded() / 1e6
    }

    private static func fraction(_ value: FanSpeedValue?, default fallback: Double) -> Double {
        switch value {
        case nil: return fallback
        case .percent(let percent), .rpm(let percent): return percent / 100
        case .maximum: return 1
        }
    }

    var tomlInlineTable: String {
        var fields = ["type = \(TOMLFormat.string(type))", "start = \(start)", "end = \(end)"]
        if let min { fields.append("min = \(TOMLFormat.string(min.configString))") }
        if let max { fields.append("max = \(TOMLFormat.string(max.configString))") }
        if let steepness { fields.append("steepness = \(steepness)") }
        if let steps { fields.append("steps = \(steps)") }
        return "{ " + fields.joined(separator: ", ") + " }"
    }
}

// MARK: - Reading and writing the file

extension DaemonConfig {
    /// A missing file is the defaults. A file that fails to parse is the defaults
    /// too, with an error the daemon keeps and reports.
    static func load(path: String) -> (config: DaemonConfig, error: String?) {
        guard FileManager.default.fileExists(atPath: path) else {
            return (DaemonConfig(), nil)
        }
        do {
            let text = try String(contentsOfFile: path, encoding: .utf8)
            return (try TOMLDecoder().decode(DaemonConfig.self, from: text), nil)
        } catch {
            logger.error("Unable to parse \(path, privacy: .public): \(String(describing: error), privacy: .public)")
            return (DaemonConfig(), "config at \(path) failed to parse, running on defaults: \(String(describing: error))")
        }
    }

    /// Writes the whole file atomically (temporary file, then rename).
    func write(toPath path: String) throws {
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        var text = """
        [battery]
        limit = \(TOMLFormat.string(battery.limit))
        sleep_policy = \(TOMLFormat.string(battery.sleep_policy))
        magsafe_led = \(battery.magsafe_led ? "true" : "false")
        force_discharge = \(battery.force_discharge ? "true" : "false")

        [fan]
        profile = \(TOMLFormat.string(fan.profile))
        interval = \(fan.interval)
        \(fan.battery_interval.map { "battery_interval = \($0)\n" } ?? "")\(fan.follow_app ? "follow_app = true\n" : "")\(fan.restore_profile.map { "restore_profile = \(TOMLFormat.string($0))\n" } ?? "")
        [safety]
        temp_ceiling = \(FanSafetyGuard(configuredCeilingCelsius: safety.temp_ceiling).configuredCeilingCelsius)
        allow_below_minimum = \(safety.allow_below_minimum ? "true" : "false")

        [update]
        check = \(update.check ? "true" : "false")

        """
        for curve in fan.curves {
            text += TOMLFormat.curve(curve)
        }
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }
}

// MARK: - Saving

extension PulseDaemon {
    /// Saves a change the user asked for: on disk first, then in memory, so a
    /// failed write leaves both as they were. Refused while the file fails to
    /// parse: `config` then holds the defaults, and writing them would erase the
    /// user's curves.
    func saveConfigLocked(_ change: (inout DaemonConfig) -> Void) throws {
        try rejectIfConfigUnreadableLocked()
        var changed = config
        change(&changed)
        try changed.write(toPath: configPath)
        config = changed
    }

    /// Applies a change that must take effect whatever the file's state (fans
    /// handed back to macOS, the app's lease): in memory first, then on disk,
    /// unless the file fails to parse.
    func applyConfigLocked(_ change: (inout DaemonConfig) -> Void) throws {
        change(&config)
        guard configError == nil else { return }
        try config.write(toPath: configPath)
    }

    func rejectIfConfigUnreadableLocked() throws {
        guard let configError else { return }
        throw DaemonError.unsupported(
            "Refusing to rewrite the config while it fails to parse: \(configError). Fix the file, then restart the service."
        )
    }
}

// MARK: - TOML text

enum TOMLFormat {
    /// A TOML basic string with quotes, backslashes and control characters escaped.
    static func string(_ value: String) -> String {
        var escaped = ""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": escaped += "\\\""
            case "\\": escaped += "\\\\"
            case "\n": escaped += "\\n"
            case "\r": escaped += "\\r"
            case "\t": escaped += "\\t"
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    escaped += String(format: "\\u%04X", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return "\"\(escaped)\""
    }

    static func curve(_ curve: FanCurveConfig) -> String {
        var lines = [
            "",
            "[[fan.curves]]",
            "name = \(string(curve.name))",
            "sensors = [\(curve.sensors.map(string).joined(separator: ", "))]"
        ]
        if let label = curve.label { lines.append("label = \(string(label))") }
        if let shape = curve.shape {
            lines.append("shape = \(shape.tomlInlineTable)")
        } else {
            lines.append("points = [\(curve.points.map(fanPoint).joined(separator: ", "))]")
        }
        lines.append("hysteresis = \(curve.hysteresis)")
        if let rate = curve.slew_rate { lines.append("slew_rate = \(rateLiteral(rate))") }
        if let rate = curve.fall_slew_rate { lines.append("fall_slew_rate = \(rateLiteral(rate))") }
        if let smoothing = curve.smoothing { lines.append("smoothing = \(smoothing)") }
        if let idle = curve.idle { lines.append("idle = \(string(idle))") }
        if let aggregation = curve.aggregation { lines.append("aggregation = \(string(aggregation))") }
        if let weights = curve.weights, !weights.isEmpty {
            let pairs = weights.sorted { $0.key < $1.key }.map { "\(string($0.key)) = \($0.value)" }.joined(separator: ", ")
            lines.append("weights = { \(pairs) }")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func rateLiteral(_ rate: FanRateValue) -> String {
        switch rate {
        case .rpmPerSecond(let value): return String(value)
        case .percentPerSecond: return string(rate.configString)
        }
    }

    static func fanPoint(_ values: [FanPointValue]) -> String {
        "[" + values.map { value in
            switch value {
            case .number(let number):
                return String(number)
            case .maximum:
                return "\"max\""
            case .percent(let value):
                return "\"\(FanSpeedValue.percent(value).configString)\""
            }
        }.joined(separator: ", ") + "]"
    }
}
