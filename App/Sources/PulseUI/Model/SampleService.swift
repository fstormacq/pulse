import Foundation
import PolicyEngine
import PulseClient
import PulseProtocol

/// In-memory service with Mac mini M4-like readings, for previews, snapshots and
/// tests. Activating a profile or saving a curve updates its state.
public final class SampleService: PulseService, @unchecked Sendable {
    private let lock = NSLock()
    private var profile: String
    private var userCurves: [FanCurveSpec]
    /// The user's versions of the presets, by name.
    private var editedPresets: [String: FanCurveSpec] = [:]
    private var tick = 0
    public var failing: Bool
    public var conflictList: [FanControlConflict]
    public var latched: Bool
    /// One speed range per fan: Mac mini M4 by default, `macBookProFans` or `[]` (fanless MacBook Air).
    public var fanRanges: [FanSpeedRange]
    public var samplingInterval = 2
    /// What a daemon from 2.0 adds to its sample: the next read, its smoothed
    /// groups and memory. nil, like an older daemon.
    public var nextSampleAt: Date?
    public var smoothedGroups: [SmoothedGroupDTO]?
    public var memory: MemoryStatus?
    public var batterySamplingInterval: Int?
    public var onBattery: Bool?
    /// Latest release reported by the daemon's update check.
    public var latestVersion: String?
    /// The daemon knows the fan lease (false: an older daemon).
    public var leaseSupported = true
    /// `setFanLease` fails, as for an account that is not an administrator.
    public var leaseFails = false
    /// Every `setFanLease` received, in order.
    public private(set) var leaseActions: [FanLeaseAction] = []
    private var leaseHeld = false
    private var followsApp = false
    /// The daemon's version.
    public var daemonVersion = "0.2.4"
    /// How the daemon reports its install; nil like a daemon before 1.3 (classic).
    public var service: DaemonServiceDTO? = DaemonServiceDTO(kind: .app, appBundlePath: "/Applications/Pulse.app")
    /// Saving a curve fails, as for an account that is not an administrator.
    public var refusesWrites = false
    /// `restartService` fails.
    public var restartFails = false
    /// `restartService` calls received.
    public private(set) var restarts = 0

    /// Sends a `Tg` (GPU) temperature group; false mimics a Mac without one.
    private let hasGPU: Bool

    public static let macMiniFans = [FanSpeedRange(minimumRPM: 1000, maximumRPM: 4900)]
    /// MacBook Pro M1 Pro (14"/16"): two fans with different maxima.
    public static let macBookProFans = [FanSpeedRange(minimumRPM: 1200, maximumRPM: 5779), FanSpeedRange(minimumRPM: 1200, maximumRPM: 6241)]

    public init(profile: String = "balanced", failing: Bool = false, conflicts: [FanControlConflict] = [], latched: Bool = false,
                fanRanges: [FanSpeedRange] = SampleService.macMiniFans, hasGPU: Bool = true) {
        self.fanRanges = fanRanges
        self.hasGPU = hasGPU
        self.profile = profile
        self.failing = failing
        self.conflictList = conflicts
        self.latched = latched
        self.userCurves = [FanCurveSpec(
            name: "night", label: "Night",
            shape: try! FanCurveShape(kind: .exponential, startCelsius: 85, endCelsius: 105, maximumFraction: 0.6),
            hysteresisCelsius: 3, riseRate: .percentPerSecond(4), fallRate: .percentPerSecond(2), smoothingSeconds: 15,
            idle: .off
        ), FanCurveSpec(
            name: "steady", label: "Steady", sensors: ["Tp*"],
            points: [.init(50, .percent(5)), .init(65, .percent(15)), .init(80, .percent(45)), .init(92, .percent(80)), .init(100, .percent(100))],
            hysteresisCelsius: 2, riseRate: .percentPerSecond(6), fallRate: .percentPerSecond(3), smoothingSeconds: 8
        )]
    }

    public func telemetry() throws -> TelemetryDTO {
        try lock.withLock {
            if failing { throw PulseClientError("pulsed is not running.") }
            tick += 1
            let wave = sin(Double(tick) / 6)
            let cpu = [48.6, 57.4, 59.6, 49.3, 58.1, 60.0, 49.2, 58.0, 49.1, 57.9, 60.6, 61.2].map { $0 + wave * 6 }
            let temperatures = zip(["Tp00", "Tp01", "Tp02", "Tp04", "Tp05", "Tp06", "Tp08", "Tp09", "Tp0C", "Tp0D", "Tp0E", "Tp3P"], cpu)
                .map { TemperatureDTO(key: $0, group: "Tp", celsius: $1) }
                + (hasGPU ? [("Tg0C", 41.0), ("Tg0D", 44.2), ("Tg0H", 43.9), ("Tg0P", 43.6)] : []).map { TemperatureDTO(key: $0, group: "Tg", celsius: $1 + wave * 2) }
                + [("Ts00", 36.3), ("Ts01", 36.3), ("Ts0M", 39.5)].map { TemperatureDTO(key: $0, group: "Ts", celsius: $1) }
            // Without a lease holder, a daemon that follows the app pauses the curve.
            let paused = followsApp && !leaseHeld && self.profile != "auto"
            let profile = paused ? "auto" : self.profile
            let manual = profile != "auto"
            let fraction = manual ? 0.1 + wave * 0.05 : 0
            return TelemetryDTO(
                timestamp: Date(),
                daemonVersion: daemonVersion,
                profile: profile,
                temperatures: temperatures,
                fans: fanRanges.enumerated().map { index, range in
                    let rpm = range.rpm(forFraction: fraction)
                    return FanStatusDTO(index: index, actualRPM: rpm, targetRPM: rpm.rounded(), minimumRPM: range.minimumRPM,
                                        maximumRPM: range.maximumRPM, mode: manual ? "manual" : "auto")
                },
                curve: manual ? fanRanges.enumerated().map { index, range in
                    FanCurveStateDTO(index: index, aggregatedCelsius: cpu.max() ?? 0, effectiveCelsius: 58.4 + wave * 4,
                                     targetRPM: range.rpm(forFraction: fraction).rounded())
                } : [],
                power: [PowerReadingDTO(key: "PSTR", name: "System Power", value: 6.2, unit: "W")],
                safety: SafetyStateDTO(latched: latched, ceilingCelsius: 100, lastTripReason: latched ? "Tp3P held at 111 °C" : nil),
                lastError: nil,
                samplingInterval: samplingInterval,
                batterySamplingInterval: batterySamplingInterval,
                onBattery: onBattery,
                latestVersion: latestVersion,
                fanLease: leaseSupported
                    ? FanLeaseDTO(held: leaseHeld, followsApp: followsApp, holders: leaseHeld ? 1 : 0,
                                  pausedProfile: paused ? self.profile : nil)
                    : nil,
                service: service,
                sampleID: UInt64(tick),
                nextSampleAt: nextSampleAt,
                smoothedGroups: smoothedGroups,
                memory: memory
            )
        }
    }

    public func setSamplingInterval(_ seconds: Int?, onBattery: Bool) throws {
        lock.withLock {
            if onBattery { batterySamplingInterval = seconds } else if let seconds { samplingInterval = seconds }
        }
    }

    public func curves() throws -> FanCurveListDTO {
        try lock.withLock {
            if failing { throw PulseClientError("pulsed is not running.") }
            return FanCurveListDTO(
                activeProfile: profile,
                curves: FanCurvePresets.all.map {
                    FanCurveEntryDTO(builtin: true, modified: editedPresets[$0.name] != nil, spec: editedPresets[$0.name] ?? $0)
                }
                    + userCurves.map { FanCurveEntryDTO(builtin: false, spec: $0) },
                invalid: [:]
            )
        }
    }

    public func activate(profile name: String) throws {
        try lock.withLock {
            if failing { throw PulseClientError("pulsed is not running.") }
            guard name == "auto" || FanCurvePresets.named(name) != nil || userCurves.contains(where: { $0.name == name }) else {
                throw PulseClientError("Fan profile '\(name)' is not configured.")
            }
            profile = name
        }
    }

    public func upsert(_ spec: FanCurveSpec, activate: Bool) throws {
        try spec.validate()
        if refusesWrites { throw PulseClientError("Write requests require root or an admin user.") }
        lock.withLock {
            if let preset = FanCurvePresets.named(spec.name) {
                editedPresets[spec.name] = spec == preset ? nil : spec
            } else {
                userCurves.removeAll { $0.name == spec.name }
                userCurves.append(spec)
            }
            if activate { profile = spec.name }
        }
    }

    public func delete(curve name: String) throws {
        lock.withLock {
            guard FanCurvePresets.named(name) == nil else {
                editedPresets[name] = nil
                return
            }
            userCurves.removeAll { $0.name == name }
            if profile == name { profile = "auto" }
        }
    }

    public func setFanLease(_ action: FanLeaseAction) throws {
        try lock.withLock {
            guard leaseSupported else { throw CocoaError(.featureUnsupported) }
            if leaseFails { throw PulseClientError("Write requests require root or an admin user.") }
            leaseActions.append(action)
            switch action {
            case .hold: leaseHeld = true; followsApp = true
            case .release: leaseHeld = false
            case .keepRunning: leaseHeld = false; followsApp = false
            case .followApp: followsApp = true
            }
        }
    }

    /// The connection ends as for a quit, a crash or a daemon restart: the
    /// lease is gone, `follow_app` stays.
    public func dropConnection() {
        lock.withLock { leaseHeld = false }
    }

    public func conflicts() -> [FanControlConflict] {
        lock.withLock { conflictList }
    }

    public func restartService() throws {
        try lock.withLock {
            guard service?.kind == .app else { throw CocoaError(.featureUnsupported) }
            if restartFails { throw PulseClientError("Write requests require root or an admin user.") }
            restarts += 1
        }
    }

    public func installCommandLineTool() throws -> CommandLineToolDTO {
        CommandLineToolDTO(linkPath: "/usr/local/bin/pulse", target: "/Applications/Pulse.app/Contents/Helpers/pulse")
    }

    /// `removePulse` calls received.
    public private(set) var removals = 0

    public func removePulse() throws -> RemovalDTO {
        try lock.withLock {
            guard service != nil else { throw CocoaError(.featureUnsupported) }
            removals += 1
            return RemovalDTO(removed: ["/etc/pulse", "/usr/local/bin/pulse"])
        }
    }
}

extension PulseStore {
    /// A store filled with `samples` ticks of sample data, for previews and snapshots.
    @MainActor
    /// `stressTest` names a curve whose stress test is shown as running (nothing runs).
    public static func preview(_ service: SampleService = SampleService(), samples: Int = 60,
                               updates: UpdateCenter? = nil, serviceSetup: ServiceSetup? = nil,
                               stressTest: String? = nil) async -> PulseStore {
        let store = PulseStore(service: service, fallback: nil, updates: updates, serviceSetup: serviceSetup, memory: { .sample })
        if let stressTest {
            store.stressTestDidStart(StressTestModel(profile: stressTest.lowercased(), title: stressTest, service: nil, store: store))
        }
        let start = Date().addingTimeInterval(-Double(samples) * 2)
        for index in 0..<samples {
            await store.refresh(forceLists: index == 0, now: start.addingTimeInterval(Double(index) * 2))
        }
        return store
    }
}
