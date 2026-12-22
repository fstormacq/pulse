import Foundation
import IOKit.ps
import OSLog
import ProductIdentity
import PolicyEngine
import SMCCore
import PulseProtocol

private let logger = Logger(subsystem: ProductIdentity.logSubsystem, category: "daemon")
/// Debug only (`log stream --level debug --predicate 'category == "sampling"'`):
/// each read and each sample served, to check that clients share them.
let samplingLogger = Logger(subsystem: ProductIdentity.logSubsystem, category: "sampling")

/// Pulse: configurable sampling interval. The 1 Hz timer stays (it is cheap
/// without SMC reads); a full tick, which reads ~50 SMC keys, runs only every
/// `[fan] interval` seconds, or every second near the safety ceiling.
extension PulseDaemon {
    private static let samplingIntervalRange = 1...5
    static let defaultSamplingInterval = 2
    /// Within this many degrees of a sensor's ceiling, ticks run every second so
    /// the guard trips as fast as with a 1 s interval (it needs two readings).
    private static let fastSamplingMarginCelsius = 20.0
    /// Timer jitter tolerance when deciding whether a tick is due.
    private static let samplingTolerance: TimeInterval = 0.25

    static func clampedSamplingInterval(_ seconds: Int) -> Int {
        min(max(seconds, samplingIntervalRange.lowerBound), samplingIntervalRange.upperBound)
    }

    /// A number from the config file, clamped before the conversion: `Int` traps
    /// on nan, infinities and values it cannot hold.
    static func clampedSamplingInterval(_ seconds: Double) -> Int {
        guard seconds.isFinite else { return defaultSamplingInterval }
        return Int(min(max(seconds, Double(samplingIntervalRange.lowerBound)), Double(samplingIntervalRange.upperBound)).rounded())
    }

    /// The interval the next tick uses: the configured one, or 1 s while the
    /// guard is latched or a sensor is near its ceiling.
    private func effectiveSamplingIntervalLocked() -> TimeInterval {
        if safetyGuard.isLatched || nearSafetyCeilingLocked() { return 1 }
        return TimeInterval(configuredSamplingIntervalLocked())
    }

    /// `battery_interval` on battery when set, `interval` otherwise.
    private func configuredSamplingIntervalLocked() -> Int {
        (onBattery == true ? config.fan.battery_interval : nil) ?? config.fan.interval
    }

    /// Tracks the power source (adapter or battery) through an IOKit
    /// notification on the main run loop: no polling.
    func observePowerSource() {
        let update: () -> Void = { [weak self] in
            guard let queue = self?.queue else { return }
            let value = Self.readOnBattery()
            queue.async { [weak self] in self?.onBattery = value }
        }
        update()
        let box = Unmanaged.passRetained(PowerSourceCallback(update)).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            Unmanaged<PowerSourceCallback>.fromOpaque(context).takeUnretainedValue().handler()
        }, box)?.takeRetainedValue() else {
            Unmanaged<PowerSourceCallback>.fromOpaque(box).release()
            return
        }
        // The run loop retains the source for the daemon's lifetime.
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
    }

    /// true on battery, false on the adapter, nil when unknown (desktop Macs
    /// report the adapter).
    private static func readOnBattery() -> Bool? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return nil }
        return type == kIOPSBatteryPowerValue
    }

    private func nearSafetyCeilingLocked() -> Bool {
        guard let temperatures = sample?.snapshot.temperatures else { return false }
        return temperatures.contains { reading in
            let sample = FanTemperatureSample(sensor: reading.key, celsius: reading.celsius)
            return reading.celsius.isFinite
                && reading.celsius >= safetyGuard.effectiveCeiling(for: sample) - Self.fastSamplingMarginCelsius
        }
    }

    /// Called by the 1 Hz timer. Battery discharge tracking keeps its 1 s cadence.
    func samplingTickLocked(now: Date = Date()) {
        lastTimerFire = now
        if let last = lastSampledTick,
           now.timeIntervalSince(last) < effectiveSamplingIntervalLocked() - Self.samplingTolerance {
            evaluateForegroundDischargeLocked()
            return
        }
        lastSampledTick = now
        tickLocked(now: now)
    }

    // MARK: The shared sample

    /// How long after their last request clients still count as watching:
    /// two missed polls, plus room for a slow one.
    private static let watchingGraceIntervals = 2.0
    private static let watchingGraceSeconds: TimeInterval = 1.5
    /// A sample this much older than the interval is stale (the timer is late,
    /// or nothing has read since): a request then reads the sensors itself.
    private static let staleMarginSeconds: TimeInterval = 1

    /// Whether a client asked for telemetry recently enough that ticks should
    /// keep a sample ready for it.
    func clientsWatchingLocked(now: Date) -> Bool {
        guard let lastClientRequest else { return false }
        let grace = Self.watchingGraceIntervals * effectiveSamplingIntervalLocked() + Self.watchingGraceSeconds
        return now.timeIntervalSince(lastClientRequest) < grace
    }

    /// Reads the sensors once and publishes the result as the shared sample.
    /// `forClients`: also power and memory, which only clients show.
    @discardableResult
    func takeSampleLocked(now: Date, forClients: Bool) -> SharedSample? {
        guard let reader else { return nil }
        let snapshot = reader.snapshot(includingBatteryAndPower: false)
        sampleCount += 1
        var next = SharedSample(id: sampleCount, sampledAt: now, snapshot: snapshot,
                                smoothedGroups: smoothGroupsLocked(snapshot.temperatures, now: now))
        if forClients { addClientReadingsLocked(to: &next) }
        sample = next
        samplingLogger.debug("Read sample \(next.id, privacy: .public) (\(forClients ? "for clients" : "for the fans", privacy: .public))")
        return next
    }

    private func addClientReadingsLocked(to sample: inout SharedSample) {
        sample.power = reader?.powerReadings() ?? []
        sample.memory = readMemory()
    }

    /// The sample a request is served: the current one when fresh (completed
    /// with power and memory the first time a client needs them), otherwise a
    /// new read, which also moves the next tick one interval after it.
    func sampleForClientLocked(now: Date) -> SharedSample? {
        lastClientRequest = now
        if var current = sample,
           now.timeIntervalSince(current.sampledAt) < effectiveSamplingIntervalLocked() + Self.staleMarginSeconds {
            if current.power == nil {
                addClientReadingsLocked(to: &current)
                sample = current
            }
            return current
        }
        guard reader != nil else { return sample }
        samplingLogger.debug("Sample stale on request: reading now")
        lastSampledTick = now
        return takeSampleLocked(now: now, forClients: true)
    }

    /// When the next tick reads the sensors: the first fire of the 1 Hz timer
    /// at least one interval after the last read. nil before any read.
    func nextSampleDateLocked(now: Date) -> Date? {
        guard reader != nil, let last = lastSampledTick else { return nil }
        let due = last.addingTimeInterval(effectiveSamplingIntervalLocked() - Self.samplingTolerance)
        guard let fire = lastTimerFire else { return last.addingTimeInterval(effectiveSamplingIntervalLocked()) }
        let target = max(due, now)
        let seconds = max(1, (target.timeIntervalSince(fire)).rounded(.up))
        return fire.addingTimeInterval(seconds)
    }

    /// Smooths each group's average and hottest sensor, as `pulse status` and
    /// the app summarize them, over `TelemetryDTO.smoothingSeconds`.
    private func smoothGroupsLocked(_ readings: [TemperatureReading], now: Date) -> [SmoothedGroupDTO] {
        var groups: [String: [Double]] = [:]
        for reading in readings where FanTemperatureSample.plausibleCelsius.contains(reading.celsius) {
            groups[reading.group, default: []].append(reading.celsius)
        }
        groupSmoothers = groupSmoothers.filter { groups[$0.key] != nil }
        return groups.keys.sorted().map { group in
            let values = groups[group] ?? []
            var smoother = groupSmoothers[group] ?? GroupSmoother()
            let average = smoother.average.update(values.reduce(0, +) / Double(values.count), now: now)
            let maximum = smoother.maximum.update(values.max() ?? 0, now: now)
            groupSmoothers[group] = smoother
            return SmoothedGroupDTO(group: group, averageCelsius: average, maximumCelsius: maximum)
        }
    }

    /// Sets the interval on the adapter (`onBattery: false`) or on battery;
    /// `nil` on battery means "same as on the adapter".
    func setSamplingInterval(_ seconds: Int?, onBattery: Bool = false) throws {
        if let seconds, !Self.samplingIntervalRange.contains(seconds) {
            throw DaemonError.unsupported("The sampling interval must be between \(Self.samplingIntervalRange.lowerBound) and \(Self.samplingIntervalRange.upperBound) seconds.")
        }
        guard seconds != nil || onBattery else {
            throw DaemonError.unsupported("The sampling interval on the power adapter cannot be cleared.")
        }
        try queue.sync {
            if onBattery {
                guard config.fan.battery_interval != seconds else { return }
                try saveConfigLocked { $0.fan.battery_interval = seconds }
            } else {
                guard let seconds, config.fan.interval != seconds else { return }
                try saveConfigLocked { $0.fan.interval = seconds }
            }
            logger.notice("Sampling interval \(onBattery ? "on battery" : "on adapter", privacy: .public) set to \(seconds.map { "\($0) s" } ?? "same as adapter", privacy: .public)")
        }
    }
}

/// One read of the sensors, served to every client until the next.
struct SharedSample {
    var id: UInt64
    var sampledAt: Date
    var snapshot: SensorSnapshot
    var smoothedGroups: [SmoothedGroupDTO]
    /// Read with the sample while clients watch, or added by the first request.
    var power: [NamedReading]?
    var memory: MemoryStatus?
}

struct GroupSmoother {
    var average = TemperatureSmoother(timeConstantSeconds: TelemetryDTO.smoothingSeconds)
    var maximum = TemperatureSmoother(timeConstantSeconds: TelemetryDTO.smoothingSeconds)
}

private final class PowerSourceCallback {
    let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
}
