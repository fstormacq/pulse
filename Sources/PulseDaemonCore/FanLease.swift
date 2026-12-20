import Foundation
import os
import ProductIdentity
import PulseProtocol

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

/// A stress test's profile under test: who switched to it, and what it replaced.
struct TemporaryProfile: Equatable {
    var owner: UUID
    var previous: String
}

private let logger = Logger(subsystem: ProductIdentity.logSubsystem, category: "lease")

extension PulseDaemon {
    /// The effective profile is the paused one: curves wait for a lease.
    private var curvesPausedForLeaseLocked: Bool {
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
                restoreReplacedProfileLocked(owner: owner)
                guard fanLeaseHolders.remove(owner) != nil else { return }
                logger.notice("Fan lease released (\(self.fanLeaseHolders.count, privacy: .public) left)")
                pauseCurvesIfUnownedLocked()
            case .keepRunning:
                fanLeaseHolders.remove(owner)
                try setFollowsAppLocked(false)
                resumeCurvesLocked()
            case .followApp:
                try setFollowsAppLocked(true)
                pauseCurvesIfUnownedLocked()
            }
        }
    }

    /// The connection of a possible holder ended (invalidated or interrupted).
    /// A stress test it was running ends with it: its replaced profile comes back.
    func fanLeaseConnectionEnded(owner: UUID) {
        queue.async { [self] in
            restoreReplacedProfileLocked(owner: owner)
            guard fanLeaseHolders.remove(owner) != nil else { return }
            logger.notice("Fan lease holder disconnected (\(self.fanLeaseHolders.count, privacy: .public) left)")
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
        logger.notice("Profile \(self.config.fan.profile, privacy: .public) waits for the app to take the fan lease")
    }

    /// The last holder is gone: hand every fan back to macOS, keep the saved profile.
    private func pauseCurvesIfUnownedLocked() {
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
            logger.error("Handing the fans back failed: \(String(describing: error), privacy: .public)")
        }
        manualFanTargets.removeAll()
        fanCurveEngines.removeAll()
        lastCurveEvaluations.removeAll()
        curveIdleSince.removeAll()
        handedOffFans.removeAll()
        stoppedFans.removeAll()
        runtimeFanProfile = "auto"
        logger.notice("No app holds the fan lease: fans handed back to macOS, profile \(self.config.fan.profile, privacy: .public) paused")
    }

    private func resumeCurvesLocked() {
        guard runtimeFanProfile == "auto" else { return }
        runtimeFanProfile = nil
        fanCurveEngines.removeAll()
        if config.fan.profile != "auto" {
            logger.notice("Fan lease taken: profile \(self.config.fan.profile, privacy: .public) resumes")
        }
        evaluateFanSubsystemLocked()
    }

    // MARK: Stress test profile

    /// Called when a profile is saved. A temporary one (a stress test's profile
    /// under test) remembers the profile it replaced, in memory and in the config
    /// (`restore_profile`); a second temporary switch by the same run keeps the
    /// first one. Any other choice is final and forgets it.
    func noteTemporaryProfileLocked(owner: UUID?, replaced: String) {
        if let owner {
            let original = temporaryProfile?.previous ?? replaced
            temporaryProfile = TemporaryProfile(owner: owner, previous: original)
            config.fan.restore_profile = original
        } else {
            temporaryProfile = nil
            config.fan.restore_profile = nil
        }
    }

    /// The connection that switched to a stress test's profile went away
    /// before the run put the old one back (the app or the CLI crashed, was
    /// killed or quit): put it back now.
    private func restoreReplacedProfileLocked(owner: UUID) {
        guard let temporaryProfile, temporaryProfile.owner == owner else { return }
        self.temporaryProfile = nil
        // The safety guard holds the fans (latched, or waiting for the Mac to stay
        // cool): re-applying a curve now would trip it again. `restore_profile`
        // already holds the original; the safety restore brings it back.
        if safetyGuard.isLatched || safetyRestoreQuietSince != nil {
            logger.notice("The stress test's connection ended during a safety trip: profile \(temporaryProfile.previous, privacy: .public) comes back once the Mac is cool")
            return
        }
        logger.notice("The stress test's connection ended: profile \(temporaryProfile.previous, privacy: .public) restored")
        applyRestoredProfileLocked(temporaryProfile.previous)
    }

    /// At start: a stress test's profile is still saved because the daemon
    /// stopped (crash, upgrade, reboot) before the run restored the old one.
    func restoreReplacedProfileAtStartupLocked() {
        guard let previous = config.fan.restore_profile else { return }
        logger.notice("A stress test never finished: profile \(previous, privacy: .public) restored")
        applyRestoredProfileLocked(previous, evaluate: false)
    }

    /// `evaluate` is false at start: the daemon runs nothing before `start()`.
    func applyRestoredProfileLocked(_ previous: String, evaluate: Bool = true) {
        // The replaced profile may have been deleted meanwhile.
        let profile = previous == "auto" || (try? fanCurveSpecLocked(named: previous)) != nil
            || previous == "quiet" || previous == "full" ? previous : "auto"
        let paused = runtimeFanProfile == "auto"
        if profile == "auto", evaluate {  // at start, the startup reconcile does it
            try? restoreFansAutoLocked(indices: capabilities.fans.map(\.index))
        }
        manualFanTargets.removeAll()
        fanCurveEngines.removeAll()
        lastCurveEvaluations.removeAll()
        runtimeFanProfile = paused ? "auto" : nil
        config.fan.profile = profile
        config.fan.restore_profile = nil
        if configError == nil {
            do {
                try config.write(toPath: configPath)
            } catch {
                lastError = String(describing: error)
            }
        }
        if evaluate { evaluateFanSubsystemLocked() }
    }

    private func setFollowsAppLocked(_ follows: Bool) throws {
        guard config.fan.follow_app != follows else { return }
        config.fan.follow_app = follows
        // Rewriting a file that failed to parse would replace it with defaults:
        // keep the choice in memory only until the user fixes it.
        guard configError == nil else { return }
        try config.write(toPath: configPath)
    }
}
