import Foundation
import PulseClient
import PulseProtocol

/// How the menu bar item arranges its readings.
public enum MenuBarLayout: String, CaseIterable, Identifiable, Sendable {
    /// One line: `52°  1450`.
    case inline
    /// Two small lines per column (`CPU 52°` over `FAN 1450`): narrower.
    case stacked

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .inline: return "Inline"
        case .stacked: return "Stacked"
        }
    }
}

/// A reading that can appear in the menu bar.
public enum MenuBarItem: String, CaseIterable, Identifiable, Sendable {
    case cpu
    case gpu
    case fan
    case power
    case memory
    case swap

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cpu: return "CPU temperature"
        case .gpu: return "GPU temperature"
        case .fan: return "Fan speed"
        case .power: return "Power draw"
        case .memory: return "Memory used"
        case .swap: return "Swap used"
        }
    }

    public var shortLabel: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .fan: return "FAN"
        case .power: return "PWR"
        case .memory: return "RAM"
        case .swap: return "SWP"
        }
    }

    /// Name on the toggle buttons in Settings, where the full title would not fit in a row.
    public var chipTitle: String {
        switch self {
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .fan: return "Fan"
        case .power: return "Power"
        case .memory: return "Memory"
        case .swap: return "Swap"
        }
    }

    var isTemperature: Bool { self == .cpu || self == .gpu }

    /// The formats offered for this reading, the default first. A single one needs no choice.
    public var formats: [ReadingFormat] {
        switch self {
        case .cpu, .gpu: return [.average, .hottest]
        case .fan: return [.rpm, .percent]
        case .memory: return [.percent, .used, .free]
        case .power, .swap: return []
        }
    }

    /// Power (watts) and swap (gigabytes used) show one way only; their format is unused.
    public var defaultFormat: ReadingFormat { formats.first ?? .used }

    /// A bare `72%` or `0.3G` could be read as the fan or anything else, so
    /// memory readings keep their label even on one line.
    var alwaysLabelled: Bool { self == .memory || self == .swap }
}

/// How one menu bar reading shows its value. Each item offers its own formats.
public enum ReadingFormat: String, CaseIterable, Identifiable, Sendable {
    case average
    case hottest
    case rpm
    case percent
    case used
    case free

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .average: return "Average"
        case .hottest: return "Hottest sensor"
        case .rpm: return "RPM"
        case .percent: return "Percent"
        case .used: return "GB used"
        case .free: return "GB free"
        }
    }

    /// The short name on a reading's button in Settings (`CPU max`).
    var shortTitle: String {
        switch self {
        case .average: return "avg"
        case .hottest: return "max"
        case .rpm: return "RPM"
        case .percent: return "%"
        case .used: return "used"
        case .free: return "free"
        }
    }
}

/// One reading of the menu bar, in the order the user chose.
public struct MenuBarReading: Equatable, Identifiable, Sendable {
    public var item: MenuBarItem
    public var format: ReadingFormat
    /// No duplicates: an item appears once, so it identifies its reading.
    public var id: MenuBarItem { item }

    /// A format the item doesn't offer falls back to its default.
    public init(_ item: MenuBarItem, _ format: ReadingFormat? = nil) {
        self.item = item
        self.format = format.flatMap { item.formats.contains($0) ? $0 : nil } ?? item.defaultFormat
    }

    /// `RAM`, or `FREE` for free memory, which would otherwise read as used.
    public var label: String { item == .memory && format == .free ? "FREE" : item.shortLabel }

    /// The text on its button in Settings: `CPU max`, `Memory used`, `Power`.
    public var buttonTitle: String {
        item.formats.count > 1 ? "\(item.chipTitle) \(format.shortTitle)" : item.chipTitle
    }
}

/// Which reading of a sensor group represents its temperature.
public enum TemperatureMetric: String, CaseIterable, Identifiable, Sendable {
    case cpuAverage
    case cpuMaximum

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .cpuAverage: return "Average"
        case .cpuMaximum: return "Hottest sensor"
        }
    }
}

public enum FanSpeedUnit: String, CaseIterable, Identifiable, Sendable {
    case rpm
    case percent

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rpm: return "RPM"
        case .percent: return "Percent"
        }
    }
}

/// The glyph at the start of the menu bar item.
public enum MenuBarIcon: String, CaseIterable, Identifiable, Sendable {
    /// A dot coloured by temperature that beats faster as the Mac heats up.
    case pulse
    /// The heartbeat trace from the app icon.
    case heartbeat
    case fan
    case none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pulse: return "Pulse dot"
        case .heartbeat: return "Heartbeat"
        case .fan: return "Fan"
        case .none: return "None"
        }
    }

    /// Icons that can beat with the temperature.
    public var canAnimate: Bool { self == .pulse || self == .heartbeat }
}

/// When the pulse icon beats. Each beat redraws every status item replica
/// (~15 ms of AppKit work on macOS 26; "always" measured at ~2.5% CPU), so
/// beating only when warm keeps the idle cost at zero.
public enum HeartbeatMode: String, CaseIterable, Identifiable, Sendable {
    case off
    case whenWarm
    case always

    public static let warmThresholdCelsius = 65.0

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "Off"
        case .whenWarm: return "When warm"
        case .always: return "Always"
        }
    }

    public func beats(celsius: Double?) -> Bool {
        switch self {
        case .off: return false
        case .always: return true
        case .whenWarm: return (celsius ?? 0) >= Self.warmThresholdCelsius
        }
    }
}

/// UserDefaults keys, shared by @AppStorage in views and the status item.
public enum SettingsKey {
    public static let menuBarIcon = "menuBarIcon"
    public static let menuBarHeartbeat = "menuBarHeartbeat"
    public static let menuBarMonochrome = "menuBarMonochrome"
    /// Legacy: replaced by an empty `menuBarItems` (see `migrateLegacySettings`).
    public static let menuBarShowsReadings = "menuBarShowsReadings"
    public static let menuBarLayout = "menuBarLayout"
    /// The readings in order with their format: `cpu:hottest,fan:rpm,memory:used`.
    public static let menuBarReadings = "menuBarReadings"
    /// Legacy: the readings before they had an order and a format each.
    public static let menuBarItems = "menuBarItems"
    /// Legacy: average or hottest, for every temperature in the menu bar.
    public static let temperatureMetric = "temperatureMetric"
    /// Fan speed in the popover and the curve editor (and, before per-reading
    /// formats, in the menu bar).
    public static let fanSpeedUnit = "fanSpeedUnit"
    /// Notify when the safety guard hands the fans back to macOS (default on).
    public static let safetyNotifications = "safetyNotifications"
    /// Curves keep running after the app quits (default off: the app holds
    /// the daemon's fan lease, and quitting hands the fans back to macOS).
    public static let keepCurvesRunning = "keepCurvesRunning"
}

/// Everything that decides what the menu bar item looks like.
public struct MenuBarConfiguration: Equatable, Sendable {
    public static let defaultItems: [MenuBarItem] = [.cpu, .fan]

    public var icon: MenuBarIcon
    public var heartbeat: HeartbeatMode
    /// No colour in the menu bar: the pulse dot follows the menu bar's ink.
    public var monochrome: Bool
    public var layout: MenuBarLayout
    public var readings: [MenuBarReading]

    public var items: [MenuBarItem] { readings.map(\.item) }

    public init(icon: MenuBarIcon = .pulse, heartbeat: HeartbeatMode = .whenWarm, monochrome: Bool = false,
                layout: MenuBarLayout = .stacked, readings: [MenuBarReading]) {
        self.icon = icon
        self.heartbeat = heartbeat
        self.monochrome = monochrome
        self.layout = layout
        self.readings = readings
    }

    /// Readings in the canonical order, with one temperature metric and one fan
    /// unit for all: the settings before each reading had its own.
    public init(
        icon: MenuBarIcon = .pulse,
        heartbeat: HeartbeatMode = .whenWarm,
        monochrome: Bool = false,
        layout: MenuBarLayout = .stacked,
        items: [MenuBarItem] = defaultItems,
        metric: TemperatureMetric = .cpuAverage,
        unit: FanSpeedUnit = .rpm
    ) {
        self.init(icon: icon, heartbeat: heartbeat, monochrome: monochrome, layout: layout,
                  readings: Self.readings(items: items, metric: metric, unit: unit))
    }

    static func readings(items: [MenuBarItem], metric: TemperatureMetric, unit: FanSpeedUnit) -> [MenuBarReading] {
        MenuBarItem.allCases.filter(items.contains).map { item in
            switch item {
            case .cpu, .gpu: return MenuBarReading(item, metric == .cpuMaximum ? .hottest : .average)
            case .fan: return MenuBarReading(item, unit == .percent ? .percent : .rpm)
            default: return MenuBarReading(item)
            }
        }
    }

    public static func load(from defaults: UserDefaults = .standard) -> MenuBarConfiguration {
        MenuBarConfiguration(
            icon: defaults.string(forKey: SettingsKey.menuBarIcon).flatMap(MenuBarIcon.init) ?? .pulse,
            heartbeat: defaults.string(forKey: SettingsKey.menuBarHeartbeat).flatMap(HeartbeatMode.init) ?? .whenWarm,
            monochrome: defaults.bool(forKey: SettingsKey.menuBarMonochrome),
            layout: defaults.string(forKey: SettingsKey.menuBarLayout).flatMap(MenuBarLayout.init) ?? .stacked,
            readings: defaults.string(forKey: SettingsKey.menuBarReadings).map(decodeReadings) ?? legacyReadings(defaults)
        )
    }

    static func legacyReadings(_ defaults: UserDefaults) -> [MenuBarReading] {
        readings(items: defaults.string(forKey: SettingsKey.menuBarItems).map(decodeItems) ?? defaultItems,
                 metric: defaults.string(forKey: SettingsKey.temperatureMetric).flatMap(TemperatureMetric.init) ?? .cpuAverage,
                 unit: defaults.string(forKey: SettingsKey.fanSpeedUnit).flatMap(FanSpeedUnit.init) ?? .rpm)
    }

    /// Moves older settings to the current ones, once, at launch:
    /// - "Show readings" off becomes no reading (no reading checked means the same).
    /// - The readings, the temperature metric and the fan unit become one
    ///   ordered list with a format per reading, so the menu bar looks the same.
    public static func migrateLegacySettings(in defaults: UserDefaults = .standard) {
        if let shows = defaults.object(forKey: SettingsKey.menuBarShowsReadings) as? Bool {
            if !shows { defaults.set(encodeItems([]), forKey: SettingsKey.menuBarItems) }
            defaults.removeObject(forKey: SettingsKey.menuBarShowsReadings)
        }
        if defaults.string(forKey: SettingsKey.menuBarReadings) == nil {
            defaults.set(encodeReadings(legacyReadings(defaults)), forKey: SettingsKey.menuBarReadings)
            defaults.removeObject(forKey: SettingsKey.menuBarItems)
            defaults.removeObject(forKey: SettingsKey.temperatureMetric)
        }
    }

    /// `cpu:hottest,fan:rpm,power`, in the user's order. Unknown items and
    /// repeats are dropped; a missing or unknown format falls back to the default.
    public static func decodeReadings(_ text: String) -> [MenuBarReading] {
        var seen = Set<MenuBarItem>()
        return text.split(separator: ",").compactMap { part in
            let fields = part.split(separator: ":", maxSplits: 1).map(String.init)
            guard let item = fields.first.flatMap(MenuBarItem.init), seen.insert(item).inserted else { return nil }
            return MenuBarReading(item, fields.count > 1 ? ReadingFormat(rawValue: fields[1]) : nil)
        }
    }

    public static func encodeReadings(_ readings: [MenuBarReading]) -> String {
        readings.map { $0.item.formats.count > 1 ? "\($0.item.rawValue):\($0.format.rawValue)" : $0.item.rawValue }
            .joined(separator: ",")
    }

    /// The icon actually drawn: never leave the item empty.
    public func effectiveIcon(hasReadings: Bool) -> MenuBarIcon {
        icon == .none && !hasReadings ? .pulse : icon
    }

    /// Stored as `cpu,fan`; kept in the canonical order of `MenuBarItem.allCases`.
    public static func decodeItems(_ text: String) -> [MenuBarItem] {
        let names = Set(text.split(separator: ",").map { String($0) })
        return MenuBarItem.allCases.filter { names.contains($0.rawValue) }
    }

    public static func encodeItems(_ items: [MenuBarItem]) -> String {
        MenuBarItem.allCases.filter(items.contains).map(\.rawValue).joined(separator: ",")
    }
}

/// What the menu bar item displays, with deadbands so the item only redraws
/// when the visible text changes. macOS redraws every status item replica (per
/// display and appearance) on each change.
public struct MenuBarState: Equatable, Sendable {
    /// Rounded readings (degrees, percents, gigabytes) follow the digit on screen,
    /// with a small hysteresis at the rounding edge (see `settle`): the menu bar
    /// shows what the popover shows instead of lagging it by a whole step.
    public static let degreeMargin = 0.25
    public static let percentMargin = 0.25
    public static let gigabyteMargin = 0.02 * MemoryStatus.gigabyte
    /// RPM and watts are shown unrounded and change every sample: a deadband keeps
    /// the menu bar from redrawing each second (the popover shows no watts).
    public static let rpmDeadband = 25.0
    public static let powerDeadband = 0.5

    public var cpuAverage: Double?
    public var cpuMaximum: Double?
    public var gpuAverage: Double?
    public var gpuMaximum: Double?
    public var fanRPM: Double?
    public var fanPercent: Double?
    public var powerWatts: Double?
    public var memoryPercent: Double?
    public var memoryUsedBytes: Double?
    public var memoryFreeBytes: Double?
    public var swapBytes: Double?
    public var memoryPressure: MemoryPressure?
    public var hasFan = false
    public var curveActive = false
    public var latched = false

    public init() {}

    /// The next state: values only move once they leave their deadband.
    public func updated(
        cpu: TemperatureGroupSummary?,
        gpu: TemperatureGroupSummary? = nil,
        fan: FanStatusDTO?,
        powerWatts: Double? = nil,
        memory: MemoryStatus? = nil,
        curveActive: Bool,
        latched: Bool
    ) -> MenuBarState {
        var next = self
        next.cpuAverage = Self.settle(cpuAverage, cpu?.averageCelsius, step: 1, margin: Self.degreeMargin)
        next.cpuMaximum = Self.settle(cpuMaximum, cpu?.maximumCelsius, step: 1, margin: Self.degreeMargin)
        next.gpuAverage = Self.settle(gpuAverage, gpu?.averageCelsius, step: 1, margin: Self.degreeMargin)
        next.gpuMaximum = Self.settle(gpuMaximum, gpu?.maximumCelsius, step: 1, margin: Self.degreeMargin)
        next.fanRPM = Self.damp(fanRPM, fan?.actualRPM, Self.rpmDeadband)
        next.fanPercent = Self.settle(fanPercent, fan.flatMap(PulseStore.percent), step: 1, margin: Self.percentMargin)
        next.powerWatts = Self.damp(self.powerWatts, powerWatts, Self.powerDeadband)
        next.memoryPercent = Self.settle(memoryPercent, memory?.usedPercent, step: 1, margin: Self.percentMargin)
        next.memoryUsedBytes = Self.settleGigabytes(memoryUsedBytes, memory?.usedBytes)
        next.memoryFreeBytes = Self.settleGigabytes(memoryFreeBytes, memory?.freeBytes)
        next.swapBytes = Self.settleGigabytes(swapBytes, memory?.swapUsedBytes)
        next.memoryPressure = memory?.pressure
        next.hasFan = fan != nil
        next.curveActive = curveActive
        next.latched = latched
        return next
    }

    static func damp(_ shown: Double?, _ raw: Double?, _ deadband: Double) -> Double? {
        guard let raw, raw.isFinite else { return nil }
        guard let shown, abs(raw - shown) < deadband else { return raw }
        return shown
    }

    /// Keeps the shown value until the raw one leaves the shown value's display step
    /// (`step` wide, as rounded on screen) by more than `margin`. The text then matches
    /// a fresh reading except within `margin` of a rounding edge, and jitter across
    /// that edge does not flip it back and forth.
    static func settle(_ shown: Double?, _ raw: Double?, step: Double, margin: Double) -> Double? {
        guard let raw, raw.isFinite else { return nil }
        guard let shown else { return raw }
        let displayed = (shown / step).rounded() * step
        return abs(raw - displayed) > step / 2 + margin ? raw : shown
    }

    /// `settle` with the step `Format.gigabytes` shows: 0.1 GB, or 1 GB from 100 GB.
    static func settleGigabytes(_ shown: Double?, _ raw: Double?) -> Double? {
        let value = (shown ?? 0) / MemoryStatus.gigabyte
        let step = (value < 99.95 ? 0.1 : 1) * MemoryStatus.gigabyte
        return settle(shown, raw, step: step, margin: gigabyteMargin)
    }

    public struct Entry: Equatable, Sendable {
        public var item: MenuBarItem
        public var label: String
        public var value: String
        /// Memory readings under pressure are tinted (unless the menu bar is monochrome).
        public var pressure: MemoryPressure? = nil

        /// The value needs a colour: memory or swap while macOS is short of memory.
        public var isAlert: Bool { pressure == .warning || pressure == .critical }
    }

    /// The readings to show, in order. A fan item is skipped on fanless Macs.
    public func entries(_ configuration: MenuBarConfiguration) -> [Entry] {
        configuration.readings.compactMap { reading in
            let value: String
            switch reading.item {
            case .cpu:
                value = Format.temperature(reading.format == .hottest ? cpuMaximum : cpuAverage)
            case .gpu:
                value = Format.temperature(reading.format == .hottest ? gpuMaximum : gpuAverage)
            case .fan:
                guard hasFan else { return nil }
                value = reading.format == .percent ? Format.percent(fanPercent) : Format.rpm(fanRPM)
            case .power:
                value = Format.watts(powerWatts)
            case .memory:
                switch reading.format {
                case .used: value = Format.gigabytes(memoryUsedBytes)
                case .free: value = Format.gigabytes(memoryFreeBytes)
                default: value = Format.percent(memoryPercent)
                }
            case .swap:
                value = Format.gigabytes(swapBytes)
            }
            return Entry(item: reading.item, label: reading.label, value: value,
                         pressure: reading.item.alwaysLabelled ? memoryPressure : nil)
        }
    }

    /// Single-line text. Temperatures are labelled once two of them could be
    /// confused; memory readings always are.
    public func inlineText(_ configuration: MenuBarConfiguration) -> String {
        Self.inlineText(entries(configuration))
    }

    static func inlineText(_ entries: [Entry]) -> String {
        inlineParts(entries).map(\.text).joined()
    }

    /// The single line in runs, so the renderer can colour a reading under memory pressure.
    static func inlineParts(_ entries: [Entry]) -> [(text: String, pressure: MemoryPressure?)] {
        let labelTemperatures = entries.filter { $0.item.isTemperature }.count > 1
        return entries.enumerated().map { index, entry in
            let labelled = entry.item.alwaysLabelled || (labelTemperatures && entry.item.isTemperature)
            let text = (index > 0 ? "  " : "") + (labelled ? "\(entry.label) \(entry.value)" : entry.value)
            return (text, entry.isAlert ? entry.pressure : nil)
        }
    }

    public var symbol: String {
        latched ? "exclamationmark.triangle.fill" : (curveActive ? "fan.fill" : "fan")
    }

    /// Temperature that drives the pulse: the smoothed CPU average.
    public var heatCelsius: Double? { cpuAverage }

    /// Heart rate of the pulse icon: 40 bpm at 45 °C or below, 120 bpm at 95 °C or above.
    public static func beatsPerMinute(celsius: Double?) -> Double {
        guard let celsius, celsius.isFinite else { return 60 }
        let fraction = min(1, max(0, (celsius - 45) / 50))
        return 40 + fraction * 80
    }
}

public enum Format {
    public static func temperature(_ celsius: Double?, decimals: Int = 0) -> String {
        guard let celsius, celsius.isFinite else { return "–" }
        return String(format: "%.\(decimals)f°", celsius)
    }

    public static func rpm(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "–" }
        return "\(Int(value.rounded()))"
    }

    public static func watts(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "–" }
        return value < 10 ? String(format: "%.1fW", value) : String(format: "%.0fW", value)
    }

    /// Bytes as `11.5G`, or `128G` from 100 GB so menu bar values keep the width
    /// of `88.8G` (`unit: " GB"` for `0.3 GB`; `decimals` to force a precision).
    public static func gigabytes(_ bytes: Double?, unit: String = "G", decimals: Int? = nil) -> String {
        guard let bytes, bytes.isFinite else { return "–" }
        let value = bytes / MemoryStatus.gigabyte
        let digits = decimals ?? (value < 99.95 ? 1 : 0)
        return String(format: "%.\(digits)f", value) + unit
    }

    public static func percent(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "–" }
        return "\(Int(value.rounded()))%"
    }

    public static func fanSpeed(_ fan: FanStatusDTO?, unit: FanSpeedUnit) -> String {
        guard let fan else { return "–" }
        switch unit {
        case .rpm: return rpm(fan.actualRPM)
        case .percent: return percent(PulseStore.percent(fan))
        }
    }
}
