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
private let ioMessageCanSystemSleep = natural_t(0xe0000270)
private let ioMessageSystemWillSleep = natural_t(0xe0000280)
private let ioMessageSystemWillPowerOn = natural_t(0xe0000320)
private let ioMessageSystemHasPoweredOn = natural_t(0xe0000300)

enum ForegroundDischarge {
    case active(owner: UUID, target: Int, expiresAt: TimeInterval)
    case restoring
}

/// The state only the battery subsystem touches. The daemon owns one, as `battery`.
struct BatteryRuntime {
    var chargeMachine = ChargeStateMachine(period: PulseDaemon.period)
    var sleepMachine = SleepStateMachine(policy: .strict)
    var foregroundDischarge: ForegroundDischarge?
}

extension PulseDaemon {
    private static let foregroundDischargeLease: TimeInterval = 30

    func batteryStatus() -> BatteryStatusDTO {
        queue.sync {
            makeBatteryStatusLocked(message: nil)
        }
    }

    func setChargeLimit(_ limit: String, forceDischarge: Bool = false) throws {
        let parsedLimit = try ChargeLimit.parse(limit)
        let effectiveForceDischarge = parsedLimit.isLimiting && forceDischarge
        try queue.sync {
            if effectiveForceDischarge, battery.foregroundDischarge != nil {
                throw DaemonError.unsupported("Stop the foreground discharge before enabling force-discharge.")
            }
            let wasForcing = config.battery.force_discharge
            try saveConfigLocked {
                $0.battery.limit = limit.trimmingCharacters(in: .whitespacesAndNewlines)
                $0.battery.force_discharge = effectiveForceDischarge
            }
            // Leaving force-discharge with the adapter cut would strand the Mac
            // on battery; hand the adapter back before the policy stops owning it.
            if wasForcing, !effectiveForceDischarge, readAdapterEnabledLocked() == false {
                try? applyAdapterLocked(true)
            }
            evaluateBatteryLocked()
        }
    }

    func setChargingEnabled(_ enabled: Bool) throws {
        try queue.sync {
            try applyChargingLocked(enabled)
            evaluateBatteryLocked()
        }
    }

    func setAdapterEnabled(_ enabled: Bool, dischargeTarget: Int? = nil, owner: UUID? = nil, now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        try queue.sync {
            if let target = dischargeTarget {
                guard !enabled, (0...100).contains(target), let owner else {
                    throw DaemonError.unsupported("Foreground discharge requires an owner and a target between 0 and 100.")
                }
                guard !config.battery.force_discharge else {
                    throw DaemonError.unsupported("Stop force-discharge before starting a foreground discharge.")
                }
                if let discharge = battery.foregroundDischarge {
                    guard case .active(let currentOwner, _, _) = discharge, currentOwner == owner else {
                        throw DaemonError.unsupported("Another discharge is active or adapter restoration is pending.")
                    }
                }
                guard let charge = readNumericLocked("BUIC"), charge.isFinite else {
                    throw DaemonError.unsupported("No readable battery was found.")
                }
                guard charge > Double(target) else {
                    try restoreForegroundDischargeLocked()
                    return
                }
                battery.foregroundDischarge = .active(owner: owner, target: target, expiresAt: now + Self.foregroundDischargeLease)
                do {
                    try applyAdapterLocked(false)
                } catch {
                    let operationError = error
                    try? restoreForegroundDischargeLocked()
                    throw operationError
                }
                return
            }
            if enabled, battery.foregroundDischarge != nil {
                try restoreForegroundDischargeLocked()
            } else {
                guard battery.foregroundDischarge == nil else {
                    throw DaemonError.unsupported("A foreground discharge already controls the adapter.")
                }
                try applyAdapterLocked(enabled)
            }
            evaluateBatteryLocked()
        }
    }

    func cancelForegroundDischarge(owner: UUID) {
        queue.async { [self] in
            guard case .active(let currentOwner, _, _) = battery.foregroundDischarge, currentOwner == owner else { return }
            do {
                try restoreForegroundDischargeLocked()
            } catch {
                batteryError = String(describing: error)
                logger.error("Foreground discharge restore failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func restoreForegroundDischargeLocked() throws {
        battery.foregroundDischarge = .restoring
        try applyAdapterLocked(true)
        battery.foregroundDischarge = nil
    }

    func evaluateForegroundDischargeLocked(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let discharge = battery.foregroundDischarge else { return }
        if case .active(_, let target, let expiresAt) = discharge,
           now < expiresAt, !config.battery.force_discharge,
           let charge = readNumericLocked("BUIC"), charge.isFinite, charge > Double(target) {
            do {
                if readAdapterEnabledLocked() != false { try applyAdapterLocked(false) }
                return
            } catch {
                batteryError = String(describing: error)
            }
        }
        do {
            try restoreForegroundDischargeLocked()
        } catch {
            batteryError = String(describing: error)
            logger.error("Foreground discharge restore failed: \(String(describing: error), privacy: .public)")
        }
    }

    func reconcileAdapterStartupLocked() {
        guard capabilities.adapterControl != nil, !config.battery.force_discharge else { return }
        battery.foregroundDischarge = .restoring
        evaluateForegroundDischargeLocked()
    }

    func handleSleepMessage(_ messageType: natural_t, argument: UnsafeMutableRawPointer?) {
        let event: SleepEvent?
        switch messageType {
        case ioMessageCanSystemSleep:
            event = .canSystemSleep
        case ioMessageSystemWillSleep:
            event = .systemWillSleep
        case ioMessageSystemWillPowerOn:
            event = .systemWillPowerOn
        case ioMessageSystemHasPoweredOn:
            event = .systemHasPoweredOn
        default:
            event = nil
        }

        guard let event else {
            return
        }

        let evaluation = queue.sync { () -> SleepEvaluation in
            let limit = currentChargeLimitLocked()
            let observation = currentObservationLocked()
                ?? BatteryObservation(chargePercent: 100, isChargingAllowed: false, isPluggedIn: false)
            let evaluation = battery.sleepMachine.handle(event: event, context: SleepContext(limit: limit, observation: observation))
            do {
                if event == .systemWillSleep, battery.foregroundDischarge != nil {
                    try restoreForegroundDischargeLocked()
                }
                try applyActionsLocked(evaluation.actions)
                if evaluation.forcesReevaluation {
                    evaluateBatteryLocked()
                    if hasLocalManualFanPolicyLocked() {
                        evaluateFanSubsystemLocked()
                    }
                }
            } catch {
                batteryError = String(describing: error)
                logger.error("Sleep event handling failed: \(String(describing: error), privacy: .public)")
            }
            return evaluation
        }

        guard powerConnection != 0, let argument else {
            return
        }
        let changeID = Int(bitPattern: argument)
        if event == .canSystemSleep, evaluation.vetoesIdleSleep {
            IOCancelPowerChange(powerConnection, changeID)
        } else if event == .canSystemSleep || event == .systemWillSleep {
            IOAllowPowerChange(powerConnection, changeID)
        }
    }

    func evaluateBatteryLocked() {
        guard let observation = currentObservationLocked() else {
            // Desktop Macs have no battery: that is not an error, unless the
            // user configured a charge limit that cannot apply.
            lastEvaluation = Date()
            batteryError = currentChargeLimitLocked().isLimiting
                ? "Charge limit \(config.battery.limit) is set, but no readable battery charge/charging state was found on this Mac."
                : nil
            return
        }
        // Some Macs (e.g. M1 Pro on macOS 27) expose no charging-control keys.
        // macOS then owns charging: there is nothing to evaluate or write, and an
        // unknown "charging allowed" state must not turn into a failing re-enable
        // write every period.
        guard capabilities.chargingControl != nil else {
            lastEvaluation = Date()
            batteryError = currentChargeLimitLocked().isLimiting
                ? "Charge limit \(config.battery.limit) is set, but this Mac exposes no charging control keys; macOS manages charging."
                : nil
            return
        }
        let now = Date()
        let limit = currentChargeLimitLocked()
        let evaluation = battery.chargeMachine.evaluate(
            limit: limit,
            observation: observation,
            now: now,
            forceDischarge: config.battery.force_discharge
        )
        do {
            try applyActionsLocked(evaluation.actions)
            lastEvaluation = now
            batteryError = nil
        } catch {
            lastEvaluation = now
            batteryError = String(describing: error)
            logger.error("Battery policy evaluation failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func currentChargeLimitLocked() -> ChargeLimit {
        (try? ChargeLimit.parse(config.battery.limit)) ?? .disabled
    }

    private func currentObservationLocked() -> BatteryObservation? {
        guard let charge = readNumericLocked("BUIC") else {
            return nil
        }
        let chargingAllowed = readChargingEnabledLocked() ?? false
        // Unknown plug state defaults to true (conservative: keeps missed-beat guard active).
        let pluggedIn = readPluggedInLocked() ?? true
        return BatteryObservation(
            chargePercent: Int(charge.rounded()),
            isChargingAllowed: chargingAllowed,
            isPluggedIn: pluggedIn,
            isAdapterEnabled: readAdapterEnabledLocked()
        )
    }

    private func readChargingEnabledLocked() -> Bool? {
        guard let group = capabilities.chargingControl, let value = try? backend?.readValue(group.statusKey) else {
            return nil
        }
        return value.bytes.allSatisfy { $0 == 0 }
    }

    func readAdapterEnabledLocked() -> Bool? {
        guard let group = capabilities.adapterControl, let value = try? backend?.readValue(group.statusKey) else {
            return nil
        }
        return value.bytes.allSatisfy { $0 == 0 }
    }

    private func readPluggedInLocked() -> Bool? {
        guard let value = readNumericLocked("AC-W") else {
            return nil
        }
        return value > 0
    }


    private func applyActionsLocked(_ actions: [BatteryPolicyAction]) throws {
        for action in actions {
            switch action {
            case .setChargingEnabled(let enabled):
                try applyChargingLocked(enabled)
            case .setAdapterEnabled(let enabled):
                try applyAdapterLocked(enabled)
            case .reevaluate:
                evaluateBatteryLocked()
            }
        }
    }

    func applyChargingLocked(_ enabled: Bool) throws {
        guard let backend else {
            throw DaemonError.unsupported("AppleSMC is not available.")
        }
        guard let group = capabilities.chargingControl else {
            throw DaemonError.unsupported("Charging control keys are not available on this Mac/system.")
        }
        for write in enabled ? group.enableWrites : group.disableWrites {
            try backend.writeKey(write.key, bytes: write.bytes)
        }
    }

    func applyAdapterLocked(_ enabled: Bool) throws {
        guard let backend else {
            throw DaemonError.unsupported("AppleSMC is not available.")
        }
        guard let group = capabilities.adapterControl else {
            throw DaemonError.unsupported("Adapter control keys are not available on this Mac/system.")
        }
        for write in enabled ? group.enableWrites : group.disableWrites {
            try backend.writeKey(write.key, bytes: write.bytes)
        }
    }

    private func makeBatteryStatusLocked(message: String?) -> BatteryStatusDTO {
        let limit = currentChargeLimitLocked()
        let observation = currentObservationLocked()
        let systemLimit = (try? backend?.readValue(SystemChargeLimit.key)).flatMap { SystemChargeLimit.percent(fromBytes: $0.bytes) }
        let statusMessage: String?
        if let message {
            statusMessage = message
        } else if observation == nil {
            statusMessage = "No readable battery was found. Battery commands are read-only or unsupported on this Mac."
        } else if capabilities.chargingControl == nil {
            statusMessage = "This Mac gives Pulse no control over charging: set a limit in System Settings › Battery › Charging."
        } else {
            statusMessage = nil
        }

        let timeEstimate = PowerSourceTimeEstimate.read()
        return BatteryStatusDTO(
            timestamp: Date(),
            chargePercent: observation?.chargePercent,
            // Without charging-control keys the SMC cannot tell whether charging
            // is allowed; ask the OS instead of reporting "disabled".
            isCharging: capabilities.chargingControl == nil ? timeEstimate.isCharging : observation?.isCharging,
            pluggedIn: readPluggedInLocked(),
            chargingControlSupported: capabilities.chargingControl != nil,
            adapterControlSupported: capabilities.adapterControl != nil,
            chargingControlGroup: capabilities.chargingControl?.identifier,
            adapterControlGroup: capabilities.adapterControl?.identifier,
            configuredLimit: limit.configString,
            lowerBound: limit.lowerBound,
            upperBound: limit.upperBound,
            sleepPolicy: battery.sleepMachine.policy.rawValue,
            message: statusMessage,
            timeToEmptyMinutes: timeEstimate.toEmpty,
            timeToFullMinutes: timeEstimate.toFull,
            forceDischarge: config.battery.force_discharge,
            foregroundDischargeSupported: true,
            systemChargeLimit: systemLimit
        )
    }
}
