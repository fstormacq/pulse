import Foundation
import PolicyEngine
import SMCCore
import PulseClient
import PulseProtocol

/// Everything the app needs from the system. Implementations block, so the store
/// calls them off the main actor.
public protocol PulseService: Sendable {
    func telemetry() throws -> TelemetryDTO
    func curves() throws -> FanCurveListDTO
    func activate(profile: String) throws
    func upsert(_ spec: FanCurveSpec, activate: Bool) throws
    func delete(curve name: String) throws
    func conflicts() -> [FanControlConflict]
    /// The daemon's `[fan] interval` (or `battery_interval`), 1 to 5 seconds
    /// between sensor reads; nil on battery means "same as on the adapter".
    func setSamplingInterval(_ seconds: Int?, onBattery: Bool) throws
    /// Takes or gives up the fan lease on this service's connection. Only
    /// for a daemon whose telemetry reports `fanLease`.
    func setFanLease(_ action: FanLeaseAction) throws
    /// Switches to a stress test's profile under test; the daemon puts the
    /// replaced profile back if the app dies before the run restores it.
    func activateForStressTest(profile: String) throws
    /// Ends a stress test: what it replaced comes back.
    func endStressTest(restoring profile: String) throws
    /// Pulse.app's service only: exits so launchd starts the app's current
    /// `pulsed` (after an update).
    func restartService() throws
    /// Pulse.app's service only: links /usr/local/bin/pulse to the app's CLI.
    func installCommandLineTool() throws -> CommandLineToolDTO
    /// "Uninstall Pulse completely", root part: fans back to macOS, config,
    /// `pulse` link and service files removed. Services from 1.3 on.
    func removePulse() throws -> RemovalDTO
}

extension PulseService {
    public func setSamplingInterval(_ seconds: Int?, onBattery: Bool) throws {
        throw CocoaError(.featureUnsupported)
    }

    public func setFanLease(_ action: FanLeaseAction) throws {
        throw CocoaError(.featureUnsupported)
    }

    public func activateForStressTest(profile: String) throws {
        try activate(profile: profile)
    }

    public func endStressTest(restoring profile: String) throws {
        try activate(profile: profile)
    }

    public func restartService() throws {
        throw CocoaError(.featureUnsupported)
    }

    public func installCommandLineTool() throws -> CommandLineToolDTO {
        throw CocoaError(.featureUnsupported)
    }

    public func removePulse() throws -> RemovalDTO {
        throw CocoaError(.featureUnsupported)
    }
}

/// Talks to `pulsed` over XPC. The client is recreated when the daemon cannot
/// be reached: an NSXPCConnection to a service that was not registered yet
/// stays invalid, so installing the daemon while the app runs would otherwise
/// never be noticed. An error the daemon replied with keeps the connection:
/// it carries the fan lease, and dropping it would hand the fans back.
public final class DaemonPulseService: PulseService, @unchecked Sendable {
    private let lock = NSLock()
    private var client: DaemonClient?

    public init() {}

    private func withClient<T>(_ body: (DaemonClient) throws -> T) throws -> T {
        try lock.withLock {
            let current = client ?? DaemonClient()
            client = current
            do {
                return try body(current)
            } catch {
                if (error as? PulseClientError)?.isConnectionFailure == true { client = nil }
                throw error
            }
        }
    }

    public func telemetry() throws -> TelemetryDTO { try withClient { try $0.getTelemetry() } }
    public func curves() throws -> FanCurveListDTO { try withClient { try $0.listFanCurves() } }
    public func activate(profile: String) throws { try withClient { try $0.setFanProfile(profile) } }
    public func upsert(_ spec: FanCurveSpec, activate: Bool) throws { try withClient { try $0.upsertFanCurve(spec, activate: activate) } }
    public func delete(curve name: String) throws { try withClient { try $0.deleteFanCurve(named: name) } }
    public func conflicts() -> [FanControlConflict] { FanControlConflicts.detect() }
    public func setSamplingInterval(_ seconds: Int?, onBattery: Bool) throws {
        try withClient { try $0.setSamplingInterval(seconds: seconds, onBattery: onBattery) }
    }
    public func setFanLease(_ action: FanLeaseAction) throws { try withClient { try $0.setFanLease(action) } }
    public func activateForStressTest(profile: String) throws { try withClient { try $0.setFanProfile(profile, temporary: true) } }
    public func endStressTest(restoring profile: String) throws { try withClient { try $0.endTemporaryProfile(restoring: profile) } }
    public func restartService() throws { try withClient { try $0.restartService() } }
    public func installCommandLineTool() throws -> CommandLineToolDTO { try withClient { try $0.installCommandLineTool() } }
    public func removePulse() throws -> RemovalDTO { try withClient { try $0.removePulse() } }
}

/// Read-only fallback when the daemon is not installed: reads the SMC directly,
/// which needs no privileges.
public final class DirectSensorService: @unchecked Sendable {
    private let lock = NSLock()
    private var reader: SensorReader?

    public init() {}

    public func telemetry() throws -> TelemetryDTO {
        try lock.withLock {
            if reader == nil {
                reader = SensorReader(backend: try SMCConnection())
            }
            guard let snapshot = reader?.snapshot() else {
                throw CocoaError(.featureUnsupported)
            }
            return TelemetryDTO(
                timestamp: snapshot.timestamp,
                daemonVersion: "",
                profile: "auto",
                temperatures: snapshot.temperatures.compactMap {
                    $0.celsius.isFinite ? TemperatureDTO(key: $0.key, group: $0.group, celsius: $0.celsius) : nil
                },
                fans: snapshot.fans.map {
                    FanStatusDTO(index: $0.index, actualRPM: $0.actualRPM, targetRPM: $0.targetRPM,
                                 minimumRPM: $0.minimumRPM, maximumRPM: $0.maximumRPM, mode: $0.mode ?? "unknown")
                },
                curve: [],
                power: snapshot.power.compactMap { reading in
                    reading.value.map { PowerReadingDTO(key: reading.key, name: reading.name, value: $0, unit: reading.unit) }
                },
                safety: SafetyStateDTO(latched: false, ceilingCelsius: FanSafetyGuard.defaultCeilingCelsius, lastTripReason: nil),
                lastError: nil
            )
        }
    }
}
