import Foundation
import Observation
import ProductIdentity
import PulseClient
import PulseProtocol

/// New releases, and the fan control service after an upgrade.
///
/// An upgrade (Homebrew or a download) replaces Pulse.app, but the running
/// service keeps the `pulsed` it started with. When the app's service runs
/// another version than the app, the app asks it to restart, once: launchd
/// starts it again through the launcher, which runs the new `pulsed`. No
/// password and no new approval. If the restart fails, the popover offers to
/// try again. Only for the service of this very copy of Pulse; a classic
/// install is `ServiceSetup`'s (it moves to the app's service).
@MainActor
@Observable
public final class UpdateCenter {
    public enum ServiceState: Equatable, Sendable {
        /// The daemon runs this app's version, or there is nothing to compare.
        case current
        /// The service is restarting with this app's version.
        case updating(installed: String, available: String)
        /// The service runs another version; the restart failed or did not take.
        case outdated(installed: String, available: String, error: String?)
    }

    public private(set) var service: ServiceState = .current
    /// A release newer than this app (shown in About).
    public private(set) var newerVersion: String?
    /// The same, unless the user chose to hide it (the popover's notice).
    public private(set) var availableVersion: String?
    public let channel: InstallChannel
    public let appVersion: String
    /// This copy of Pulse: only its own service is restarted.
    public let bundlePath: String

    @ObservationIgnored private let restarter: @Sendable () throws -> Void
    @ObservationIgnored private let fetchLatest: @Sendable () async -> String?
    @ObservationIgnored private let defaults: UserDefaults
    /// Daemon versions already restarted (or tried) during this run: one try each.
    @ObservationIgnored private var attempted: Set<String> = []
    /// When the last restart was asked, to wait for the new version to answer.
    @ObservationIgnored private var restartedAt: Date?
    @ObservationIgnored private var latestKnown: String?
    @ObservationIgnored private var lastOwnCheck: Date?
    @ObservationIgnored private var checking = false
    /// Called after the service was replaced, to poll the new daemon at once.
    @ObservationIgnored var onServiceUpdated: (@MainActor () async -> Void)?

    static let dismissedKey = "dismissedUpdateVersion"
    /// Without a daemon (monitoring only) the app asks GitHub itself, at most this often.
    static let ownCheckInterval: TimeInterval = 24 * 60 * 60
    /// How long a restarted service may take to answer with the new version.
    static let restartGrace: TimeInterval = 20

    public init(
        appVersion: String = ProductIdentity.version,
        bundlePath: String = Bundle.main.bundlePath,
        channel: InstallChannel,
        defaults: UserDefaults = .standard,
        restarter: @escaping @Sendable () throws -> Void,
        fetchLatest: @escaping @Sendable () async -> String?
    ) {
        self.appVersion = appVersion
        self.bundlePath = bundlePath
        self.channel = channel
        self.defaults = defaults
        self.restarter = restarter
        self.fetchLatest = fetchLatest
    }

    /// The app's own: restarts its service through `service` and asks GitHub for releases.
    public static func live(service: any PulseService) -> UpdateCenter {
        UpdateCenter(
            channel: .detect(executablePath: Bundle.main.executablePath ?? Bundle.main.bundlePath),
            restarter: { try service.restartService() },
            fetchLatest: { await latestRelease() }
        )
    }

    /// Never restarts anything and never goes online: previews, snapshots and tests.
    public static func inert(appVersion: String = ProductIdentity.version) -> UpdateCenter {
        UpdateCenter(appVersion: appVersion, bundlePath: "", channel: .download,
                     defaults: UserDefaults(suiteName: "pulse-inert-updates") ?? .standard,
                     restarter: {}, fetchLatest: { nil })
    }

    // MARK: Polling

    /// Called by the store after each poll: `daemonVersion` is nil without a daemon.
    func observe(daemonVersion: String?, service: DaemonServiceDTO? = nil, latestFromDaemon: String?, now: Date = Date()) {
        if let daemonVersion {
            observeService(daemonVersion: daemonVersion, service: service, now: now)
        }
        if let latestFromDaemon {
            latestKnown = latestFromDaemon
        } else if daemonVersion == nil, !checking, lastOwnCheck.map({ now.timeIntervalSince($0) >= Self.ownCheckInterval }) ?? true {
            lastOwnCheck = now
            checking = true
            Task {
                let latest = await fetchLatest()
                checking = false
                if let latest { latestKnown = latest }
                updateAvailableVersion()
            }
        }
        updateAvailableVersion()
    }

    /// Whether `service` was started from this copy of Pulse.
    func isOwnService(_ service: DaemonServiceDTO?) -> Bool {
        guard let service, service.kind == .app, let path = service.appBundlePath, !bundlePath.isEmpty else { return false }
        return URL(fileURLWithPath: path).standardizedFileURL.path == URL(fileURLWithPath: bundlePath).standardizedFileURL.path
    }

    private func observeService(daemonVersion: String, service running: DaemonServiceDTO?, now: Date) {
        guard isOwnService(running), daemonVersion != appVersion else {
            restartedAt = nil
            if service != .current { service = .current }
            return
        }
        if case .updating = service {
            // The old version can still answer for a moment before it exits.
            guard let restartedAt, now.timeIntervalSince(restartedAt) > Self.restartGrace else { return }
            service = .outdated(installed: daemonVersion, available: appVersion,
                                error: "It still runs \(daemonVersion) after a restart.")
            return
        }
        if attempted.insert(daemonVersion).inserted {
            restartService(installed: daemonVersion, now: now)
        } else if service == .current {
            service = .outdated(installed: daemonVersion, available: appVersion, error: nil)
        }
    }

    // MARK: Actions

    /// The popover's "Restart Service" after a failed automatic restart.
    public func updateService() {
        guard case .outdated(let installed, _, _) = service else { return }
        restartService(installed: installed, now: Date())
    }

    /// Hides the "new version" notice until a newer release comes out.
    public func dismissAvailableVersion() {
        guard let availableVersion else { return }
        defaults.set(availableVersion, forKey: Self.dismissedKey)
        updateAvailableVersion()
    }

    private func restartService(installed: String, now: Date) {
        let available = appVersion
        service = .updating(installed: installed, available: available)
        restartedAt = now
        let restarter = self.restarter
        Task {
            let result = await Task.detached { Result { try restarter() } }.value
            switch result {
            case .success:
                // Stays `.updating` until a poll shows the new version.
                await onServiceUpdated?()
            case .failure(let error):
                restartedAt = nil
                service = .outdated(installed: installed, available: available, error: error.localizedDescription)
            }
        }
    }

    private func updateAvailableVersion() {
        var newer: String?
        if let latestKnown, PulseProtocolInfo.isVersion(latestKnown, newerThan: appVersion) {
            newer = latestKnown.hasPrefix("v") ? String(latestKnown.dropFirst()) : latestKnown
        }
        let available = newer == defaults.string(forKey: Self.dismissedKey) ? nil : newer
        if newer != newerVersion { newerVersion = newer }
        if available != availableVersion { availableVersion = available }
    }

    // MARK: GitHub

    /// The latest release's tag, or nil on any failure (offline, rate limit…).
    nonisolated static func latestRelease() async -> String? {
        guard let url = URL(string: ProductIdentity.latestReleaseAPIURL) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("\(ProductIdentity.cliName)-app/\(ProductIdentity.version)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["tag_name"] as? String
    }
}
