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

extension PulseDaemon {
    func fansStatus() -> FansStatusDTO {
        queue.sync {
            makeFansStatusLocked(message: nil)
        }
    }

    /// `temporaryFor`: a fan test's connection; what it replaces comes back when
    /// the test or that connection ends.
    func setFanManual(index: Int, rpm: Double, force: Bool, temporaryFor owner: UUID? = nil) throws {
        try queue.sync {
            try rejectIfSafetyLatchedLocked()
            let target = try normalizedFanRPM(index: index, rpm: rpm, force: force)
            if owner != nil { temporaryProfile = temporaryProfileLocked(owner: owner) }
            let result = try setManualFanTargetLocked(index: index, rpm: target)
            manualFanTargets[index] = target
            fanCurveEngines.removeAll()
            runtimeFanProfile = "manual"
            logger.notice("Fan \(index, privacy: .public) manual target \(target, privacy: .public) RPM via \(result.unlockPath.rawValue, privacy: .public)")
        }
    }

    func setFanAuto(index: Int?) throws {
        try queue.sync {
            try restoreFansAutoLocked(indices: index.map { [$0] } ?? capabilities.fans.map(\.index))
            if index == nil {
                temporaryProfile = nil
                forgetSafetyRestoreLocked()
                manualFanTargets.removeAll()
                fanCurveEngines.removeAll()
                runtimeFanProfile = nil
                try applyConfigLocked {
                    $0.fan.restore_profile = nil
                    $0.fan.profile = "auto"
                }
                lastError = nil
            } else if let index {
                manualFanTargets.removeValue(forKey: index)
                if manualFanTargets.isEmpty, runtimeFanProfile == "manual" {
                    runtimeFanProfile = nil
                }
            }
        }
    }

    /// `temporaryFor`: a stress test's connection switching to the profile under
    /// test; the replaced profile comes back if that connection ends first.
    func setFanProfile(_ name: String, temporaryFor owner: UUID? = nil) throws {
        try queue.sync {
            let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let temporary = temporaryProfileLocked(owner: owner)
            let change: (inout DaemonConfig) -> Void = {
                $0.fan.profile = normalized
                $0.fan.restore_profile = temporary?.previous
            }
            if normalized == "auto" {
                // Always possible: macOS takes the fans back whatever the file's state.
                try restoreFansAutoLocked(indices: capabilities.fans.map(\.index))
                manualFanTargets.removeAll()
                fanCurveEngines.removeAll()
                runtimeFanProfile = nil
                forgetSafetyRestoreLocked()
                temporaryProfile = temporary
                try applyConfigLocked(change)
                lastError = nil
            } else {
                try rejectIfSafetyLatchedLocked()
                guard capabilities.fans.contains(where: { $0.modeKey != nil }) else {
                    throw DaemonError.unsupported("No writable fan mode keys were detected on this Mac/system.")
                }
                _ = try curveForProfileLocked(normalized, range: firstFanRangeLocked())
                try saveConfigLocked(change)
                manualFanTargets.removeAll()
                fanCurveEngines.removeAll()
                runtimeFanProfile = nil
                forgetSafetyRestoreLocked()
                temporaryProfile = temporary
            }
            evaluateFanSubsystemLocked()
        }
    }

    private func fanControllerLocked() throws -> FanController {
        guard let backend else {
            throw DaemonError.unsupported("AppleSMC is not available.")
        }
        return FanController(backend: backend, capabilities: capabilities)
    }

    private func normalizedFanRPM(index: Int, rpm: Double, force: Bool) throws -> Double {
        guard rpm.isFinite, rpm >= 0 else {
            throw DaemonError.unsupported("Fan RPM must be a non-negative finite number.")
        }
        let status = try fanControllerLocked().status(index: index)
        let minimum = status.minimumRPM ?? 0
        let maximum = status.maximumRPM ?? rpm

        // The reported maximum is a hard ceiling under all circumstances.
        let capped = min(maximum, rpm)

        if capped >= minimum {
            return capped
        }
        // Below-idle targets reduce cooling below what the firmware considers safe.
        // This is double-gated: the --force flag alone is not enough — the operator
        // must also opt in via `[safety] allow_below_minimum = true` in the config
        // (editing the root-owned config is itself an administrative act).
        guard force else {
            return minimum
        }
        guard config.safety.allow_below_minimum else {
            throw DaemonError.unsupported(
                "Targets below the fan's minimum (\(Int(minimum)) RPM) are dangerous and disabled. "
                    + "To enable, set `allow_below_minimum = true` under [safety] in \(configPath) and retry. "
                    + "The thermal safety guard remains active regardless."
            )
        }
        logger.notice("Below-minimum fan target \(capped, privacy: .public) RPM accepted for fan \(index, privacy: .public) (allow_below_minimum enabled)")
        return capped
    }

    /// One tick: read the sensors once, then drive the fan subsystem.
    func tickLocked(now: Date = Date()) {
        evaluateForegroundDischargeLocked()
        // Each SMC read blocks ~0.2 ms on the SMC and wakes the thread: a full
        // snapshot is ~60 reads. Skip it when nothing needs temperatures: no
        // curve or guard, and no client watching (telemetry then reads on demand).
        let needsSamples = tickNeedsSamplesLocked()
        let watching = clientsWatchingLocked(now: now)
        var samples: [FanTemperatureSample] = []
        if needsSamples || watching, let sample = takeSampleLocked(now: now, forClients: watching), needsSamples {
            samples = Self.fanSamples(sample.snapshot)
        }
        evaluateFanSubsystemLocked(samples: samples)
    }

    func evaluateFanSubsystemLocked(samples providedSamples: [FanTemperatureSample]? = nil) {
        guard backend != nil, !capabilities.fans.isEmpty else {
            return
        }

        if !pendingFanRestores.isEmpty {
            for index in pendingFanRestores.sorted() {
                do {
                    try restoreFansAutoLocked(indices: [index])
                } catch {
                    // Keep an error that says more ("reselect the profile").
                    if lastError == nil || lastError == pendingRestoreError { lastError = String(describing: error) }
                    pendingRestoreError = String(describing: error)
                }
            }
            // Handed back at last: only that error is over.
            if pendingFanRestores.isEmpty, lastError == pendingRestoreError { lastError = nil }
        }
        let samples = (providedSamples ?? temperatureSamplesLocked()).filter { $0.celsius.isFinite }
        let profile = currentFanProfileLocked()
        let manualPolicyActive = manualPolicyActiveLocked(profile: profile)

        // The guard is stateful (latch); it must be evaluated every tick — including
        // with manualPolicyActive == false — so the latch can release after cooling.
        safetyGuard.configuredCeilingCelsius = FanSafetyGuard(
            configuredCeilingCelsius: config.safety.temp_ceiling
        ).configuredCeilingCelsius
        let wasLatched = safetyGuard.isLatched
        let decision = safetyGuard.evaluate(samples: samples, manualPolicyActive: manualPolicyActive)
        if decision.forceAuto {
            // Every latched tick under manual control repeats the decision; only
            // the transition is a new trip.
            if !wasLatched {
                noteSafetyTripLocked(reason: decision.reason ?? "unknown")
            }
            handFansBackForSafetyLocked(reason: decision.reason ?? "unknown")
            return
        }
        if wasLatched, !safetyGuard.isLatched, safetyRestoresProfile {
            safetyRestoreQuietSince = now()
        }
        if restoreSafetyProfileIfCoolLocked(samples: samples) {
            return  // the restored profile runs from the next tick
        }

        guard manualPolicyActive else {
            consecutiveFanPolicyFailures = 0
            return
        }
        guard pendingFanRestores.isEmpty else { return }

        do {
            if profile == "manual" {
                try reapplyManualFanTargetsLocked()
            } else if profile != "auto" {
                try evaluateFanProfileLocked(profile: profile, samples: samples)
            }
            consecutiveFanPolicyFailures = 0
            lastError = nil
        } catch {
            lastError = String(describing: error)
            logger.error("Fan policy evaluation failed: \(String(describing: error), privacy: .public)")
            consecutiveFanPolicyFailures += 1
            if consecutiveFanPolicyFailures >= Self.fanPolicyFailureLimit {
                // Pulse no longer controls the fans it holds in manual mode: hand
                // them back. Not thermal, so the latch stays open and the profile
                // does not resume on its own (it would fail the same way).
                let reason = "fan control failed \(consecutiveFanPolicyFailures) times in a row: \(String(describing: error))"
                consecutiveFanPolicyFailures = 0
                forgetSafetyRestoreLocked()
                lastSafetyTripReason = reason
                handFansBackForSafetyLocked(reason: reason)
                lastError = reason + "; fans handed back to macOS, profile not resumed automatically (reselect it)"
            }
        }
    }

    /// Ticks in a row a fan policy may fail before the fans go back to macOS.
    static let fanPolicyFailureLimit = 3

    /// A new guard trip: record it, cancel a pending restore, and stop restoring
    /// the profile automatically when trips repeat (the profile cannot hold this
    /// load; restoring it would cycle auto ↔ manual).
    private func noteSafetyTripLocked(reason: String) {
        let date = now()
        safetyTripDates = safetyTripDates.filter {
            date.timeIntervalSince($0) < FanSafetyGuard.repeatedTripWindowSeconds
        } + [date]
        safetyRestoreQuietSince = nil
        lastSafetyTripReason = reason
        if safetyTripDates.count >= 2 {
            safetyRestoresProfile = false
            lastError = "profile not restored after repeated safety trips; reselect it manually"
        } else {
            safetyRestoresProfile = true
        }
    }

    /// Hands every fan back to macOS. The saved profile is set aside in
    /// `restore_profile` (kept if a stress test already put the original there)
    /// so it survives a daemon restart (`restoreReplacedProfileAtStartupLocked`).
    /// A fan that refuses auto joins `pendingFanRestores`, retried every tick.
    private func handFansBackForSafetyLocked(reason: String) {
        logger.notice("Fan safety: \(reason, privacy: .public); restoring all fans to auto")
        let indices = capabilities.fans.map(\.index)
        do {
            try restoreFansAutoLocked(indices: indices, clearPolicy: true)
        } catch {
            retryHandBackLocked(indices, after: error)
            logger.error("Fan safety restore failed: \(String(describing: error), privacy: .public)")
        }
        manualFanTargets.removeAll()
        fanCurveEngines.removeAll()
        runtimeFanProfile = nil
        guard config.fan.profile != "auto" else { return }
        do {
            try applyConfigLocked {
                $0.fan.restore_profile = $0.fan.restore_profile ?? $0.fan.profile
                $0.fan.profile = "auto"
            }
        } catch {
            lastError = String(describing: error)
            logger.error("Saving the safety hand-back failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// After a released trip: once every sensor has stayed at/below its release
    /// threshold for `profileRestoreQuietSeconds`, the profile set aside comes back.
    /// Returns true when it did.
    private func restoreSafetyProfileIfCoolLocked(samples: [FanTemperatureSample]) -> Bool {
        guard let since = safetyRestoreQuietSince, !safetyGuard.isLatched else { return false }
        let date = now()
        guard safetyGuard.allAtOrBelowReleaseThreshold(samples) else {
            safetyRestoreQuietSince = date
            return false
        }
        guard date.timeIntervalSince(since) >= FanSafetyGuard.profileRestoreQuietSeconds else { return false }
        forgetSafetyRestoreLocked()
        guard let previous = config.fan.restore_profile else { return false }
        temporaryProfile = nil
        logger.notice("Temperatures stayed low: profile \(previous, privacy: .public) restored after the safety trip")
        applyRestoredProfileLocked(previous, evaluate: false)
        return true
    }

    /// An explicit choice (or a non-thermal hand-back) ends any automatic restore.
    private func forgetSafetyRestoreLocked() {
        safetyRestoresProfile = false
        safetyRestoreQuietSince = nil
    }

    /// "Manual policy active" covers direct manual targets, residual Ftst/manual
    /// modes, and curve profiles (which drive fans via manual mode every tick).
    private func manualPolicyActiveLocked(profile: String) -> Bool {
        ftstGate.hasManualFans
            || !manualFanTargets.isEmpty
            || (profile != "auto" && profile != "manual")
    }

    /// Whether this tick needs fresh temperatures: the safety guard while fans
    /// are under manual control or latched (to release it), and curves.
    /// With macOS driving the fans, nothing does.
    func tickNeedsSamplesLocked() -> Bool {
        guard reader != nil else { return false }
        return safetyGuard.isLatched
            || safetyRestoreQuietSince != nil
            || (!capabilities.fans.isEmpty && backend != nil && manualPolicyActiveLocked(profile: currentFanProfileLocked()))
    }

    private func rejectIfSafetyLatchedLocked() throws {
        guard pendingFanRestores.isEmpty else {
            throw DaemonError.unsupported("Manual fan control is unavailable until pending auto restoration succeeds.")
        }
        guard safetyGuard.isLatched else {
            return
        }
        let board = safetyGuard.releaseThreshold(for: FanTemperatureSample(sensor: "", celsius: 0))
        let hotSpot = safetyGuard.releaseThreshold(
            for: FanTemperatureSample(sensor: FanSafetyGuard.hotSpotSensorPrefix, celsius: 0)
        )
        throw DaemonError.unsupported(
            "Fan safety guard is latched (overheat or unreadable temperature sensors). "
                + "Fans stay under system control until every sensor is "
                + "\(Int(FanSafetyGuard.releaseHysteresisCelsius))C below its own ceiling "
                + "(\(String(format: "%g", board))C, \(FanSafetyGuard.hotSpotSensorPrefix)* hot spots \(String(format: "%g", hotSpot))C)."
        )
    }

    private func reapplyManualFanTargetsLocked() throws {
        guard !manualFanTargets.isEmpty else {
            return
        }
        for (index, rpm) in manualFanTargets.sorted(by: { $0.key < $1.key }) {
            if let fan = capabilities.fans.first(where: { $0.index == index }),
               !fanTargetNeedsWriteLocked(fan: fan, target: rpm, range: fanRangeLocked(fan)) {
                continue
            }
            _ = try setManualFanTargetLocked(index: index, rpm: rpm)
        }
    }

    func setManualFanTargetLocked(index: Int, rpm: Double) throws -> FanManualResult {
        do {
            let result = try fanControllerLocked().setManual(
                index: index,
                rpm: rpm,
                otherManualFansRemaining: ftstGate.otherManualFansRemain(afterLeaving: index)
            )
            ftstGate.enterManual(index: index)
            return result
        } catch {
            manualFanTargets.removeValue(forKey: index)
            if case FanControlError.restorationFailed = error {
                ftstGate.enterManual(index: index)
                pendingFanRestores.insert(index)
            } else {
                _ = ftstGate.leaveManual(index: index)
            }
            throw error
        }
    }

    private func evaluateFanProfileLocked(profile: String, samples: [FanTemperatureSample]) throws {
        guard !samples.isEmpty else {
            throw DaemonError.unsupported("No readable temperature sensors are available for fan profile '\(profile)'.")
        }
        for fan in capabilities.fans {
            let maximum = readNumericLocked(fan.maximumKey) ?? 6000
            let minimum = readNumericLocked(fan.minimumKey) ?? 0
            let range = FanSpeedRange(minimumRPM: minimum, maximumRPM: maximum)
            let curve = try curveForProfileLocked(profile, range: range)
            let freshEngine = fanCurveEngines[fan.index] == nil
            var engine = fanCurveEngines[fan.index] ?? FanCurveEngine()
            var evaluation = try engine.evaluate(curve: curve, samples: samples, now: now())
            fanCurveEngines[fan.index] = engine
            if freshEngine { curveIdleSince[fan.index] = nil }
            switch try idleActionLocked(fan, profile: profile, evaluation: evaluation, range: range, samples: samples) {
            case .followCurve:
                break
            case .handedToSystem:
                // macOS runs the fan: report what it asks for, not the curve's floor.
                evaluation.targetRPM = readNumericLocked(fan.targetKey) ?? 0
                lastCurveEvaluations[fan.index] = evaluation
                continue
            case .stopped:
                evaluation.targetRPM = 0
                lastCurveEvaluations[fan.index] = evaluation
                continue
            }
            lastCurveEvaluations[fan.index] = evaluation
            let target = min(maximum, max(minimum, evaluation.targetRPM))
            guard fanTargetNeedsWriteLocked(fan: fan, target: target, range: range) else { continue }
            _ = try setManualFanTargetLocked(index: fan.index, rpm: target)
        }
    }

    func curveForProfileLocked(_ profile: String, range: FanSpeedRange) throws -> FanCurve {
        switch profile {
        case "quiet":
            return .quiet(maxRPM: range.maximumRPM)
        case "full":
            return .full(maxRPM: range.maximumRPM)
        default:
            // Pulse presets and config curves (RPM, percent or shape) — FanCurveConfig+Spec.swift.
            return try fanCurveSpecLocked(named: profile).resolve(for: range)
        }
    }

    func restoreFansAutoLocked(indices: [Int], clearPolicy: Bool = false) throws {
        let controller = try fanControllerLocked()
        let ordered = indices.sorted()
        for (offset, index) in ordered.enumerated() {
            let laterRestores = ordered.suffix(from: offset + 1)
            let otherManual = ftstGate.otherManualFansRemain(afterLeaving: index)
                || laterRestores.isEmpty == false
            try controller.setAuto(index: index, otherManualFansRemaining: otherManual)
            _ = ftstGate.leaveManual(index: index)
            pendingFanRestores.remove(index)
            manualFanTargets.removeValue(forKey: index)
        }
        if clearPolicy {
            manualFanTargets.removeAll()
            fanCurveEngines.removeAll()
            ftstGate.removeAll()
            runtimeFanProfile = nil
            try? controller.clearFtstIfSet()
        }
    }

    /// Fans that refused to go back to macOS: retried at every tick, the error
    /// shown until they do (`evaluateFanSubsystemLocked`).
    func retryHandBackLocked(_ indices: [Int], after error: Error) {
        pendingFanRestores.formUnion(indices)
        pendingRestoreError = String(describing: error)
        lastError = pendingRestoreError
    }

    /// After a reload: the file now says "auto" (or no longer parses, which
    /// means defaults), so no policy drives the fans Pulse still holds.
    func handFansBackIfUnusedLocked() {
        guard currentFanProfileLocked() == "auto", hasLocalManualFanPolicyLocked() else { return }
        let indices = capabilities.fans.map(\.index)
        do {
            try restoreFansAutoLocked(indices: indices, clearPolicy: true)
        } catch {
            retryHandBackLocked(indices, after: error)
            logger.error("Handing the fans back after a reload failed: \(String(describing: error), privacy: .public)")
        }
    }

    func reconcileFanStartupLocked() {
        guard !hasLocalManualFanPolicyLocked(), !capabilities.fans.isEmpty else {
            evaluateFanSubsystemLocked()
            return
        }
        let modes = Dictionary(uniqueKeysWithValues: fanControllerStatusLocked().map { ($0.index, $0.rawMode ?? 0) })
        let ftst = readUInt8Locked("Ftst")
        if FanStartupReconciler().shouldRestoreAuto(hasLocalManualPolicy: false, fanModes: modes, ftstValue: ftst) {
            logger.notice("Detected leftover manual fan state at startup; restoring fans to auto")
            do {
                try restoreFansAutoLocked(indices: capabilities.fans.map(\.index), clearPolicy: true)
                // clearPolicy dropped the runtime override: a saved curve that
                // waits for the app's lease must keep waiting.
                pauseCurvesAtStartupLocked()
            } catch {
                // Likely an external fan tool re-asserting its own manual setting
                // (e.g. Macs Fan Control); surface it — never swallow a failed restore.
                lastError = String(describing: error)
                logger.error("Startup fan restore failed (external fan controller running?): \(String(describing: error), privacy: .public)")
            }
        }
    }

    func hasLocalManualFanPolicyLocked() -> Bool {
        currentFanProfileLocked() != "auto" || !manualFanTargets.isEmpty || ftstGate.hasManualFans
    }

    func currentFanProfileLocked() -> String {
        runtimeFanProfile ?? config.fan.profile
    }

    private func fanControllerStatusLocked() -> [FanStatus] {
        (try? fanControllerLocked().status()) ?? []
    }

    private func temperatureSamplesLocked() -> [FanTemperatureSample] {
        guard let sample = takeSampleLocked(now: now(), forClients: false) else { return [] }
        return Self.fanSamples(sample.snapshot)
    }

    static func fanSamples(_ snapshot: SensorSnapshot) -> [FanTemperatureSample] {
        snapshot.temperatures.compactMap {
            $0.celsius.isFinite ? FanTemperatureSample(sensor: $0.key, celsius: $0.celsius) : nil
        }
    }


    private func makeFansStatusLocked(message: String?) -> FansStatusDTO {
        let statuses = fanControllerStatusLocked().map { status in
            FanStatusDTO(
                index: status.index,
                actualRPM: status.actualRPM,
                targetRPM: status.targetRPM,
                minimumRPM: status.minimumRPM,
                maximumRPM: status.maximumRPM,
                mode: modeString(status)
            )
        }
        let statusMessage: String?
        if let message {
            statusMessage = message
        } else if capabilities.fans.isEmpty {
            statusMessage = "No fans were reported by SMC."
        } else if statuses.isEmpty {
            statusMessage = "Fan control keys are unavailable; fan status is read-only or unsupported on this Mac/system."
        } else {
            statusMessage = nil
        }
        return FansStatusDTO(
            timestamp: Date(),
            profile: currentFanProfileLocked(),
            fans: statuses,
            message: statusMessage
        )
    }

    private func modeString(_ status: FanStatus) -> String {
        if let mode = status.mode {
            switch mode {
            case .auto:
                return "auto"
            case .manual:
                return "manual"
            case .system:
                return "system"
            }
        }
        if let raw = status.rawMode {
            return "unknown(\(raw))"
        }
        return "unknown"
    }
}
