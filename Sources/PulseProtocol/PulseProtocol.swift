import Foundation
import PolicyEngine

/// The daemon's whole XPC surface: one interface serves the `pulse` CLI and the
/// menu bar app. NSXPC matches selectors, so an older daemon or client still
/// interoperates as long as no selector or reply signature changes.
@objc(PulseDaemonXPCProtocol)
public protocol PulseDaemonXPCProtocol {
    func daemonPing(withReply reply: @escaping (Data?, String?) -> Void)
    func getBatteryStatus(withReply reply: @escaping (Data?, String?) -> Void)
    func getFans(withReply reply: @escaping (Data?, String?) -> Void)
    func getCapabilities(withReply reply: @escaping (Data?, String?) -> Void)
    func getDaemonStatus(withReply reply: @escaping (Data?, String?) -> Void)
    func setFanManual(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func setFanAuto(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func setFanProfile(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func setChargeLimit(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func setChargingEnabled(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func setAdapterEnabled(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func reloadConfig(withReply reply: @escaping (Data?, String?) -> Void)
    /// Cached snapshot from the daemon's last 1 Hz tick: no extra SMC I/O.
    func getTelemetry(withReply reply: @escaping (Data?, String?) -> Void)
    func listFanCurves(withReply reply: @escaping (Data?, String?) -> Void)
    func upsertFanCurve(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    func deleteFanCurve(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    /// `[fan] interval`, 1 to 5 seconds between sensor reads.
    func setSamplingInterval(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    /// Takes, releases or gives up the app's fan lease (`FanLeaseRequestDTO`).
    /// Only call it when `TelemetryDTO.fanLease` is present: an older daemon
    /// does not know the method and would drop the message.
    func setFanLease(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void)
    /// Hands the fans back to macOS and exits, so launchd starts the app's
    /// current `pulsed` through the launcher (after an app update). App
    /// installs only; only call it when `TelemetryDTO.service` is present.
    func restartService(withReply reply: @escaping (Data?, String?) -> Void)
    /// Links /usr/local/bin/pulse to the CLI inside the app bundle the service
    /// runs from (`CommandLineToolDTO`). App installs only, like `restartService`.
    func installCommandLineTool(withReply reply: @escaping (Data?, String?) -> Void)
    /// "Uninstall Pulse completely": hands the fans back to macOS and removes
    /// everything root owns (`RemovalDTO`): the config, the `pulse` link to an
    /// app's CLI, the launcher's copy of `pulsed`, and a classic install with its
    /// job. Only call it when `TelemetryDTO.service` is present (1.3 and later).
    func removePulse(withReply reply: @escaping (Data?, String?) -> Void)
}

/// What the app asks of the daemon about its fan lease.
public enum FanLeaseAction: String, Codable, Equatable, Sendable {
    /// "Hand the fans back to macOS if I disconnect": curves run only while a
    /// holder is connected (`[fan] follow_app = true`).
    case hold
    /// Drops this connection's lease (the app quits); the fans go back to
    /// macOS if it was the last holder.
    case release
    /// Drops the lease and lets curves run without the app (`follow_app = false`).
    case keepRunning
    /// `follow_app = true` without taking a lease (`pulse config follow-app on`):
    /// curves pause at once if no app holds one.
    case followApp
}

public struct FanLeaseRequestDTO: Codable, Equatable, Sendable {
    public var action: FanLeaseAction

    public init(action: FanLeaseAction) {
        self.action = action
    }
}

/// The fan lease as seen by one connection.
public struct FanLeaseDTO: Codable, Equatable, Sendable {
    /// This connection holds a lease.
    public var held: Bool
    /// `[fan] follow_app`: curves run only while the app holds a lease.
    public var followsApp: Bool
    /// Connections holding a lease (one per running app).
    public var holders: Int
    /// The saved profile while it is paused because no app holds a lease
    /// (macOS runs the fans meanwhile); nil when nothing is paused.
    public var pausedProfile: String?

    public init(held: Bool, followsApp: Bool, holders: Int, pausedProfile: String? = nil) {
        self.held = held
        self.followsApp = followsApp
        self.holders = holders
        self.pausedProfile = pausedProfile
    }
}

public struct TemperatureDTO: Codable, Equatable, Sendable {
    public var key: String
    public var group: String
    public var celsius: Double

    public init(key: String, group: String, celsius: Double) {
        self.key = key
        self.group = group
        self.celsius = celsius
    }
}

public struct PowerReadingDTO: Codable, Equatable, Sendable {
    public var key: String
    public var name: String
    public var value: Double
    public var unit: String?

    public init(key: String, name: String, value: Double, unit: String?) {
        self.key = key
        self.name = name
        self.value = value
        self.unit = unit
    }
}

/// What the active curve computed for one fan on the last tick.
public struct FanCurveStateDTO: Codable, Equatable, Sendable {
    public var index: Int
    public var aggregatedCelsius: Double
    public var effectiveCelsius: Double
    /// What the fan is asked to do: the curve's target, or macOS's own target
    /// while `handedToSystem`.
    public var targetRPM: Double
    /// The curve is at 0% and macOS runs this fan (it may stop it, or spin it
    /// faster than the curve's floor). False from daemons that predate it.
    public var handedToSystem: Bool
    /// The curve is at 0% with `idle = "off"`: Pulse holds this fan stopped.
    public var stopped: Bool

    public init(index: Int, aggregatedCelsius: Double, effectiveCelsius: Double, targetRPM: Double,
                handedToSystem: Bool = false, stopped: Bool = false) {
        self.index = index
        self.aggregatedCelsius = aggregatedCelsius
        self.effectiveCelsius = effectiveCelsius
        self.targetRPM = targetRPM
        self.handedToSystem = handedToSystem
        self.stopped = stopped
    }

    private enum CodingKeys: String, CodingKey {
        case index, aggregatedCelsius, effectiveCelsius, targetRPM, handedToSystem, stopped
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        aggregatedCelsius = try container.decode(Double.self, forKey: .aggregatedCelsius)
        effectiveCelsius = try container.decode(Double.self, forKey: .effectiveCelsius)
        targetRPM = try container.decode(Double.self, forKey: .targetRPM)
        handedToSystem = try container.decodeIfPresent(Bool.self, forKey: .handedToSystem) ?? false
        stopped = try container.decodeIfPresent(Bool.self, forKey: .stopped) ?? false
    }
}

public struct SafetyStateDTO: Codable, Equatable, Sendable {
    public var latched: Bool
    public var ceilingCelsius: Double
    public var lastTripReason: String?
    /// `[safety] allow_below_minimum` is set, so curves with `idle = "off"` may
    /// stop fans. False from daemons that predate it.
    public var allowsStoppingFans: Bool

    public init(latched: Bool, ceilingCelsius: Double, lastTripReason: String?, allowsStoppingFans: Bool = false) {
        self.latched = latched
        self.ceilingCelsius = ceilingCelsius
        self.lastTripReason = lastTripReason
        self.allowsStoppingFans = allowsStoppingFans
    }

    private enum CodingKeys: String, CodingKey {
        case latched, ceilingCelsius, lastTripReason, allowsStoppingFans
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        latched = try container.decode(Bool.self, forKey: .latched)
        ceilingCelsius = try container.decode(Double.self, forKey: .ceilingCelsius)
        lastTripReason = try container.decodeIfPresent(String.self, forKey: .lastTripReason)
        allowsStoppingFans = try container.decodeIfPresent(Bool.self, forKey: .allowsStoppingFans) ?? false
    }
}

/// One temperature group (`Tp`, `Tg`…) smoothed by the daemon, so every
/// client shows the same calm reading instead of each smoothing on its own
/// clock. Sensors outside `FanTemperatureSample.plausibleCelsius` are left out.
public struct SmoothedGroupDTO: Codable, Equatable, Sendable {
    public var group: String
    public var averageCelsius: Double
    public var maximumCelsius: Double

    public init(group: String, averageCelsius: Double, maximumCelsius: Double) {
        self.group = group
        self.averageCelsius = averageCelsius
        self.maximumCelsius = maximumCelsius
    }
}

public struct TelemetryDTO: Codable, Equatable, Sendable {
    public var timestamp: Date
    public var daemonVersion: String
    public var profile: String
    public var temperatures: [TemperatureDTO]
    public var fans: [FanStatusDTO]
    public var curve: [FanCurveStateDTO]
    public var power: [PowerReadingDTO]
    public var safety: SafetyStateDTO
    public var lastError: String?
    /// Seconds between the daemon's sensor reads on the power adapter (and on
    /// desktop Macs); nil from daemons that predate it.
    public var samplingInterval: Int?
    /// Seconds between reads on battery; nil means the same as `samplingInterval`.
    public var batterySamplingInterval: Int?
    /// The daemon's view of the power source; nil when unknown.
    public var onBattery: Bool?
    /// Latest release seen by the daemon's daily check; nil before the first
    /// check, when it is disabled, or from daemons that predate it.
    public var latestVersion: String?
    /// The fan lease for the connection that asked; nil from daemons that
    /// predate it, which must then never receive `setFanLease`.
    public var fanLease: FanLeaseDTO?
    /// How the daemon was installed; nil from daemons that predate it (classic).
    public var service: DaemonServiceDTO?
    /// The daemon's sample this telemetry was built from: every client asking
    /// between two reads gets the same one. nil from daemons that predate it.
    public var sampleID: UInt64?
    /// When the daemon reads the sensors next; a client that asks just after
    /// gets the next sample. nil from older daemons, or while it cannot read.
    public var nextSampleAt: Date?
    /// Temperature groups smoothed over `smoothingSeconds`, once for every client.
    public var smoothedGroups: [SmoothedGroupDTO]?
    /// Memory and swap, read with the sample.
    public var memory: MemoryStatus?

    /// Time constant of the daemon's temperature smoothing (`smoothedGroups`).
    public static let smoothingSeconds: Double = 5

    /// Whole-system power (PSTR) when available, else the SoC package (PDTR).
    public var powerWatts: Double? {
        (power.first { $0.key == "PSTR" } ?? power.first { $0.key == "PDTR" })?.value
    }

    /// The interval in effect right now.
    public var currentSamplingInterval: Int? {
        (onBattery == true ? batterySamplingInterval : nil) ?? samplingInterval
    }

    public init(
        timestamp: Date,
        daemonVersion: String,
        profile: String,
        temperatures: [TemperatureDTO],
        fans: [FanStatusDTO],
        curve: [FanCurveStateDTO],
        power: [PowerReadingDTO],
        safety: SafetyStateDTO,
        lastError: String?,
        samplingInterval: Int? = nil,
        batterySamplingInterval: Int? = nil,
        onBattery: Bool? = nil,
        latestVersion: String? = nil,
        fanLease: FanLeaseDTO? = nil,
        service: DaemonServiceDTO? = nil,
        sampleID: UInt64? = nil,
        nextSampleAt: Date? = nil,
        smoothedGroups: [SmoothedGroupDTO]? = nil,
        memory: MemoryStatus? = nil
    ) {
        self.timestamp = timestamp
        self.daemonVersion = daemonVersion
        self.profile = profile
        self.temperatures = temperatures
        self.fans = fans
        self.curve = curve
        self.power = power
        self.safety = safety
        self.lastError = lastError
        self.samplingInterval = samplingInterval
        self.batterySamplingInterval = batterySamplingInterval
        self.onBattery = onBattery
        self.latestVersion = latestVersion
        self.fanLease = fanLease
        self.service = service
        self.sampleID = sampleID
        self.nextSampleAt = nextSampleAt
        self.smoothedGroups = smoothedGroups
        self.memory = memory
    }

    /// How long a client waits before asking again: until just after the
    /// daemon's next read, so it gets that sample and not the one before.
    /// Without `nextSampleAt` (older daemon), the sampling interval or `fallback`.
    public func pollDelay(now: Date = Date(), fallback: TimeInterval) -> TimeInterval {
        Self.pollDelay(nextSampleAt: nextSampleAt, samplingInterval: currentSamplingInterval, now: now, fallback: fallback)
    }

    public static func pollDelay(nextSampleAt: Date?, samplingInterval: Int?, now: Date = Date(), fallback: TimeInterval) -> TimeInterval {
        let interval = samplingInterval.map { TimeInterval(max(1, $0)) } ?? fallback
        guard let nextSampleAt else { return interval }
        let wait = nextSampleAt.timeIntervalSince(now) + Self.pollMargin
        return min(max(wait, Self.minimumPollDelay), interval + 1)
    }

    /// After the daemon's read, so the new sample is there.
    public static let pollMargin: TimeInterval = 0.15
    /// A sample that is late (the read is due but not done) is asked for again this soon.
    public static let minimumPollDelay: TimeInterval = 0.25
}

public struct FanCurveEntryDTO: Codable, Equatable, Sendable {
    /// One of Pulse's presets. It can be edited, but not renamed or deleted:
    /// deleting it removes the user's version and brings the original back.
    public var builtin: Bool
    /// A preset the user changed: `spec` is their version.
    public var modified: Bool
    public var spec: FanCurveSpec

    public init(builtin: Bool, modified: Bool = false, spec: FanCurveSpec) {
        self.builtin = builtin
        self.modified = modified
        self.spec = spec
    }

    private enum CodingKeys: String, CodingKey {
        case builtin, modified, spec
    }

    /// `modified` is absent from daemons before 2.1, whose presets were read-only.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        builtin = try container.decode(Bool.self, forKey: .builtin)
        modified = try container.decodeIfPresent(Bool.self, forKey: .modified) ?? false
        spec = try container.decode(FanCurveSpec.self, forKey: .spec)
    }
}

public struct FanCurveListDTO: Codable, Equatable, Sendable {
    public var activeProfile: String
    public var curves: [FanCurveEntryDTO]
    /// Curves present in the config file that failed validation, with the reason.
    public var invalid: [String: String]

    public init(activeProfile: String, curves: [FanCurveEntryDTO], invalid: [String: String]) {
        self.activeProfile = activeProfile
        self.curves = curves
        self.invalid = invalid
    }
}

public struct UpsertFanCurveRequestDTO: Codable, Equatable, Sendable {
    public var spec: FanCurveSpec
    /// Also make it the active profile.
    public var activate: Bool

    public init(spec: FanCurveSpec, activate: Bool = false) {
        self.spec = spec
        self.activate = activate
    }
}

public struct DeleteFanCurveRequestDTO: Codable, Equatable, Sendable {
    public var name: String

    public init(name: String) {
        self.name = name
    }
}

public struct SetSamplingIntervalRequestDTO: Codable, Equatable, Sendable {
    /// nil with `onBattery` clears the battery interval (same as the adapter).
    public var seconds: Int?
    /// Sets `[fan] battery_interval` instead of `interval`.
    public var onBattery: Bool

    public init(seconds: Int?, onBattery: Bool = false) {
        self.seconds = seconds
        self.onBattery = onBattery
    }
}

extension TelemetryDTO {
    /// The profile the user chose, also while it waits for the app
    /// (`profile` then says "auto": macOS runs the fans).
    public var chosenProfile: String { fanLease?.pausedProfile ?? profile }

    /// That choice in words, for a test that puts it back.
    public var chosenProfileLabel: String {
        if let paused = fanLease?.pausedProfile { return "profile \(paused) (paused until Pulse opens)" }
        return profile == "manual" ? "manual fan speed" : "profile \(profile)"
    }
}
