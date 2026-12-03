import Foundation
import os
import ProductIdentity
import SMCtlProtocol

// Pulse: the app's fan lease. A running app asks "hand the fans back to macOS
// if I disconnect". The daemon then runs curves only while at least one app
// holds a lease over its XPC connection: when the last one goes away (quit,
// crash, kill -9, the app trashed), the fans return to macOS at once. The
// saved profile is untouched; it comes back when an app takes a lease again.
//
// The pause is a runtime override (`runtimeFanProfile = "auto"`), so every
// path that reads the effective profile (ticks, the safety guard, sleep and
// wake, telemetry) sees macOS in charge without a special case. An explicit
// profile or manual command (the CLI over SSH) clears it, as it clears
// "manual". `[fan] follow_app` is saved so a restarted daemon (crash, upgrade,
// reboot) starts paused until the app reconnects. The CLI never takes a
// lease: without the app, `follow_app` stays false and nothing changes.

private let leaseLogger = Logger(subsystem: ProductIdentity.logSubsystem, category: "lease")

extension SmctlDaemon {
    /// The effective profile is the paused one: curves wait for a lease.
    var curvesPausedForLeaseLocked: Bool {
        runtimeFanProfile == "auto" && config.fan.profile != "auto"
    }

    func setFanLease(_ action: FanLeaseAction, owner: UUID) throws {
        try queue.sync {
            switch action {
            case .hold:
                fanLeaseHolders.insert(owner)
                try setFollowsAppLocked(true)
                resumeCurvesLocked()
            case .release:
                guard fanLeaseHolders.remove(owner) != nil else { return }
                leaseLogger.notice("Fan lease released (\(self.fanLeaseHolders.count, privacy: .public) left)")
                pauseCurvesIfUnownedLocked()
            case .keepRunning:
                fanLeaseHolders.remove(owner)
                try setFollowsAppLocked(false)
                resumeCurvesLocked()
            }
        }
    }

    /// The connection of a possible holder ended (invalidated or interrupted).
    func fanLeaseConnectionEnded(owner: UUID) {
        queue.async { [self] in
            guard fanLeaseHolders.remove(owner) != nil else { return }
            leaseLogger.notice("Fan lease holder disconnected (\(self.fanLeaseHolders.count, privacy: .public) left)")
            pauseCurvesIfUnownedLocked()
        }
    }

    func fanLeaseLocked(owner: UUID?) -> FanLeaseDTO {
        FanLeaseDTO(
            held: owner.map(fanLeaseHolders.contains) ?? false,
            followsApp: config.fan.follow_app,
            holders: fanLeaseHolders.count,
            pausedProfile: curvesPausedForLeaseLocked ? config.fan.profile : nil
        )
    }

    /// At start, nobody holds a lease yet: with `follow_app`, a saved curve
    /// waits for the app instead of driving the fans on its own (after a
    /// crash, an upgrade or at boot). The startup reconcile then hands back
    /// any fan the previous process left in manual mode.
    func pauseCurvesAtStartupLocked() {
        guard config.fan.follow_app, config.fan.profile != "auto", fanLeaseHolders.isEmpty else { return }
        runtimeFanProfile = "auto"
        leaseLogger.notice("Profile \(self.config.fan.profile, privacy: .public) waits for the app to take the fan lease")
    }

    /// The last holder is gone: hand every fan back to macOS, keep the saved profile.
    func pauseCurvesIfUnownedLocked() {
        guard config.fan.follow_app, fanLeaseHolders.isEmpty else { return }
        let curveOrManual = currentFanProfileLocked() != "auto" || !manualFanTargets.isEmpty || ftstGate.hasManualFans
        guard curveOrManual else { return }
        let indices = capabilities.fans.map(\.index)
        do {
            try restoreFansAutoLocked(indices: indices, clearPolicy: true)
        } catch {
            // Retried at every tick until it succeeds (evaluateFanSubsystemLocked).
            pendingFanRestores.formUnion(indices)
            lastError = String(describing: error)
            leaseLogger.error("Handing the fans back failed: \(String(describing: error), privacy: .public)")
        }
        manualFanTargets.removeAll()
        fanCurveEngines.removeAll()
        lastCurveEvaluations.removeAll()
        curveIdleSince.removeAll()
        handedOffFans.removeAll()
        stoppedFans.removeAll()
        runtimeFanProfile = "auto"
        leaseLogger.notice("No app holds the fan lease: fans handed back to macOS, profile \(self.config.fan.profile, privacy: .public) paused")
    }

    private func resumeCurvesLocked() {
        guard runtimeFanProfile == "auto" else { return }
        runtimeFanProfile = nil
        fanCurveEngines.removeAll()
        if config.fan.profile != "auto" {
            leaseLogger.notice("Fan lease taken: profile \(self.config.fan.profile, privacy: .public) resumes")
        }
        evaluateFanSubsystemLocked()
    }

    private func setFollowsAppLocked(_ follows: Bool) throws {
        guard config.fan.follow_app != follows else { return }
        config.fan.follow_app = follows
        // Rewriting a file that failed to parse would replace it with defaults:
        // keep the choice in memory only until the user fixes it.
        guard configError == nil else { return }
        try Self.writeConfig(config, path: configPath)
    }
}

extension XPCService {
    @objc func setFanLease(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try SMCtlProtocolCoding.decode(FanLeaseRequestDTO.self, from: requestData)
            try daemon.setFanLease(request.action, owner: owner)
        }
    }
}
