import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt
import OSLog
import PolicyEngine
import ProductIdentity
import PulseProtocol
import SMCCore

private let logger = Logger(subsystem: ProductIdentity.logSubsystem, category: "daemon")

enum DaemonError: Error, CustomStringConvertible {
    case unsupported(String)
    case unauthorized
    case untrustedClient

    var description: String {
        switch self {
        case .unsupported(let message):
            return message
        case .unauthorized:
            return "Write requests require root or an admin user."
        case .untrustedClient:
            return "Write requests require a client signed by the same Developer ID team as \(ProductIdentity.daemonName)."
        }
    }
}

public final class PulseDaemon: @unchecked Sendable {
    let configPath: String
    static let period: TimeInterval = 10

    let queue = DispatchQueue(label: "\(ProductIdentity.logSubsystem).daemon.state")
    var config = DaemonConfig()
    /// The battery subsystem's own state (Battery.swift).
    var battery = BatteryRuntime()
    var capabilities = Capabilities()
    var ftstGate = FtstGateManager()
    var manualFanTargets: [Int: Double] = [:]
    var pendingFanRestores: Set<Int> = []
    var fanCurveEngines: [Int: FanCurveEngine] = [:]
    /// A runtime override of `config.fan.profile`, never saved: "manual" for
    /// direct targets, "auto" while curves are paused for want of a fan lease.
    var runtimeFanProfile: String?
    /// Connections holding a fan lease (FanLease.swift).
    var fanLeaseHolders: Set<UUID> = []
    /// A stress test's profile under test, and the profile it replaced
    /// (FanLease.swift).
    var temporaryProfile: TemporaryProfile?
    // Stateful: carries the safety latch across ticks; ceiling refreshed from config.
    var safetyGuard = FanSafetyGuard()
    /// The one reading every client is served until the next (Sampling.swift).
    var sample: SharedSample?
    var sampleCount: UInt64 = 0
    /// The smoothed temperature groups behind `SharedSample.smoothedGroups`.
    var groupSmoothers: [String: GroupSmoother] = [:]
    /// The last telemetry request: while clients ask, ticks read the sensors
    /// even with macOS driving the fans, so they all share one sample.
    var lastClientRequest: Date?
    /// When the timer last ran a full tick (see `samplingTickLocked`).
    var lastSampledTick: Date?
    /// When the 1 Hz timer last fired: its grid gives the next read's time.
    var lastTimerFire: Date?
    /// Memory and swap for the sample; a fixed reading in tests.
    var readMemory: @Sendable () -> MemoryStatus? = MemoryStatus.current
    /// Running on battery (nil: unknown or no battery), kept current by a power
    /// source notification; selects `[fan] battery_interval`.
    var onBattery: Bool?
    var lastCurveEvaluations: [Int: FanCurveEvaluation] = [:]
    // Pulse: idle handoff state (FanCurves.swift).
    var curveIdleSince: [Int: Date] = [:]
    var handedOffFans: Set<Int> = []
    var stoppedFans: Set<Int> = []
    var now: @Sendable () -> Date = { Date() }
    var lastSafetyTripReason: String?
    /// A safety trip set the profile aside (`restore_profile`); it comes back once
    /// the latch releases and the Mac stays cool (Fans.swift). False after a
    /// non-thermal hand-back, repeated trips, or an explicit choice by the user.
    var safetyRestoresProfile = false
    /// Start of the cool period that must last before that restore.
    var safetyRestoreQuietSince: Date?
    /// Recent guard trips, for `FanSafetyGuard.repeatedTripWindowSeconds`.
    var safetyTripDates: [Date] = []
    /// Ticks in a row where applying the fan policy failed.
    var consecutiveFanPolicyFailures = 0
    /// When the battery policy last ran (`daemonStatus`).
    var lastEvaluation: Date?
    /// Fans and config; cleared when a fan policy runs again or the user makes
    /// a choice. The battery policy, which runs on its own timer, never touches it.
    var lastError: String?
    /// What `lastError` says while a fan refuses to go back to macOS.
    var pendingRestoreError: String?
    /// The last battery evaluation's error, cleared by the next good one.
    var batteryError: String?
    /// Set when the on-disk config fails to parse. The daemon keeps running on
    /// defaults, so without this the failure was invisible — `service status` showed
    /// `last error: -` while silently ignoring the user's config (issue #9).
    var configError: String?
    private var timer: DispatchSourceTimer?
    private var fanTimer: DispatchSourceTimer?
    private var updateTimer: DispatchSourceTimer?
    /// Read on `queue` (ping and telemetry).
    var latestKnownVersion: String?
    /// How this daemon was installed (app service or classic), reported to
    /// clients. Set by the entry point before `start()`, never changed after.
    public var service = DaemonServiceDTO(kind: .classic)
    /// Ends the process after handing the hardware back (`restartService`);
    /// replaced in tests.
    var terminate: @Sendable () -> Void = {}
    /// Held while the system sleeps and wakes (Battery.swift); 0 until registered.
    private(set) var powerConnection: io_connect_t = 0
    private var powerNotificationPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0

    let backend: (any SMCWriteBackend)?
    let reader: SensorReader?

    public convenience init(service: DaemonServiceDTO = DaemonServiceDTO(kind: .classic)) {
        var backend: SMCConnection?
        var initialError: String?
        do {
            backend = try SMCConnection()
        } catch {
            initialError = String(describing: error)
            logger.error("Unable to open AppleSMC: \(String(describing: error), privacy: .public)")
        }
        let reader = backend.map { SensorReader(backend: $0) }
        self.init(
            backend: backend,
            reader: reader,
            capabilities: reader?.capabilities() ?? Capabilities(),
            configPath: ProductIdentity.configPath,
            initialError: initialError
        )
        self.service = service
        terminate = { [weak self] in
            guard let self else { exit(0) }
            daemonExit(daemon: self)
        }
    }

    /// Designated initializer with injectable seams; tests drive the daemon with a
    /// mock backend, synthetic capabilities, and a temporary config path.
    init(
        backend: (any SMCWriteBackend)?,
        reader: SensorReader?,
        capabilities: Capabilities,
        configPath: String,
        initialError: String? = nil
    ) {
        self.backend = backend
        self.reader = reader
        self.capabilities = capabilities
        self.configPath = configPath
        self.lastError = initialError
        reloadConfig()
        queue.sync {
            restoreReplacedProfileAtStartupLocked()
            pauseCurvesAtStartupLocked()
        }
    }

    public func start() {
        registerPowerNotifications()
        observePowerSource()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .seconds(1), repeating: PulseDaemon.period)
        source.setEventHandler { [weak self] in
            self?.evaluateBatteryLocked()
        }
        source.resume()
        let fanSource = DispatchSource.makeTimerSource(queue: queue)
        // A tight leeway: clients ask just after the read they were told about.
        fanSource.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1), leeway: .milliseconds(20))
        fanSource.setEventHandler { [weak self] in
            self?.samplingTickLocked()
        }
        fanSource.resume()
        queue.sync {
            timer = source
            fanTimer = fanSource
            reconcileAdapterStartupLocked()
            reconcileFanStartupLocked()
        }
        startUpdateCheck()
    }

    /// Daily update check (opt-out via `[update] check = false`, read each time so
    /// a reload applies). First check is delayed so it never competes with startup;
    /// the result is cached for the CLI to surface. Failures are silent (this must
    /// never affect the daemon's real job) and retried after an hour: at boot the
    /// network is often not up yet.
    private func startUpdateCheck() {
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .seconds(10))
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.scheduleUpdateCheckLocked(after: Self.updateCheckSeconds)
            if self.config.update.check { self.performUpdateCheck() }
        }
        source.resume()
        queue.sync { updateTimer = source }
    }

    static let updateCheckSeconds = 24 * 60 * 60
    static let updateRetrySeconds = 60 * 60

    private func scheduleUpdateCheckLocked(after seconds: Int) {
        updateTimer?.schedule(deadline: .now() + .seconds(seconds), leeway: .seconds(60))
    }

    /// The release's tag in GitHub's answer; nil for anything but a success.
    static func releaseTag(data: Data?, response: URLResponse?) -> String? {
        guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json["tag_name"] as? String
    }

    private func performUpdateCheck() {
        guard let url = URL(string: ProductIdentity.latestReleaseAPIURL) else { return }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("\(ProductIdentity.cliName)/\(PulseProtocolInfo.version)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            guard let self else { return }
            let tag = Self.releaseTag(data: data, response: response)
            self.queue.async {
                guard let tag else { return self.scheduleUpdateCheckLocked(after: Self.updateRetrySeconds) }
                self.latestKnownVersion = tag
                if PulseProtocolInfo.isVersion(tag, newerThan: PulseProtocolInfo.version) {
                    logger.notice("Update available: \(tag, privacy: .public) (running \(PulseProtocolInfo.version, privacy: .public))")
                }
            }
        }
        task.resume()
    }

    func ping() -> PingDTO {
        queue.sync {
            PingDTO(ok: true, version: PulseProtocolInfo.version, timestamp: Date(), latestVersion: latestKnownVersion)
        }
    }

    func daemonStatus() -> DaemonStatusDTO {
        queue.sync {
            DaemonStatusDTO(
                timestamp: Date(),
                periodSeconds: PulseDaemon.period,
                configPath: configPath,
                lastEvaluation: lastEvaluation,
                // A config parse failure is more actionable than a transient runtime
                // error and persists until the user fixes the file, so it wins.
                lastError: configError ?? lastError ?? batteryError,
                service: service
            )
        }
    }

    func capabilitiesDTO() -> CapabilitiesDTO {
        queue.sync {
            CapabilitiesDTO(
                chargingControlSupported: capabilities.chargingControl != nil,
                adapterControlSupported: capabilities.adapterControl != nil,
                chargingControlGroup: capabilities.chargingControl?.identifier,
                adapterControlGroup: capabilities.adapterControl?.identifier,
                batteryKeys: capabilities.batteryKeys,
                fanCount: capabilities.fans.count,
                fanControlSupported: capabilities.fans.contains { $0.modeKey != nil },
                ftstAvailable: capabilities.ftstAvailable
            )
        }
    }

    func reloadConfig() {
        queue.sync {
            let wasForcing = config.battery.force_discharge
            let loaded = DaemonConfig.load(path: configPath)
            config = loaded.config
            configError = loaded.error
            let policy = (try? SleepPolicy.parse(config.battery.sleep_policy)) ?? .strict
            battery.sleepMachine.setPolicy(policy)
            if wasForcing, !config.battery.force_discharge, readAdapterEnabledLocked() == false {
                try? applyAdapterLocked(true)
            }
            handFansBackIfUnusedLocked()
            evaluateBatteryLocked()
        }
    }

    // MARK: SMC reads

    func readNumericLocked(_ key: String) -> Double? {
        guard let value = try? backend?.readValue(key) else {
            return nil
        }
        return value.decoded?.doubleValue
    }

    func readUInt8Locked(_ key: String) -> UInt8? {
        guard let value = try? backend?.readValue(key) else {
            return nil
        }
        if let number = value.decoded?.doubleValue {
            return UInt8(clamping: Int(number.rounded()))
        }
        return value.bytes.first
    }

    /// Dead-man switch: when the daemon stops, nobody maintains policy anymore, so hand
    /// control back to the system defaults (charging + adapter enabled). Best-effort —
    /// failures must never block shutdown (design §5.3/§9, "never leave a brick").
    public func restoreHardwareDefaultsBestEffort() {
        queue.sync {
            try? restoreFansAutoLocked(indices: capabilities.fans.map(\.index), clearPolicy: true)
            try? applyChargingLocked(true)
            try? applyAdapterLocked(true)
        }
    }

    private func registerPowerNotifications() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let connection = IORegisterForSystemPower(context, &port, powerCallback, &notifier)
        guard connection != 0 else {
            logger.error("IORegisterForSystemPower failed")
            return
        }

        powerConnection = connection
        powerNotificationPort = port
        powerNotifier = notifier
        if let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }
}

private func powerCallback(
    context: UnsafeMutableRawPointer?,
    service: io_service_t,
    messageType: natural_t,
    messageArgument: UnsafeMutableRawPointer?
) {
    guard let context else {
        return
    }
    let daemon = Unmanaged<PulseDaemon>.fromOpaque(context).takeUnretainedValue()
    daemon.handleSleepMessage(messageType, argument: messageArgument)
}

/// Termination hook for the executable entry point: log, restore hardware
/// defaults, then exit. Lives in the core so the entry point stays logic-free.
public func daemonHandleTermination(daemon: PulseDaemon) -> Never {
    daemonExit(daemon: daemon)
}

/// Every exit hands the fans and the charger back to macOS first.
private func daemonExit(daemon: PulseDaemon) -> Never {
    logger.notice("Exiting; restoring hardware defaults")
    daemon.restoreHardwareDefaultsBestEffort()
    exit(0)
}
