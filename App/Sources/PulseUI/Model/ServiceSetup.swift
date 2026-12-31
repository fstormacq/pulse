import Foundation
import Observation
import ProductIdentity
import PulseClient
import PulseProtocol

/// Which explanation Pulse shows before it asks macOS for the service.
public enum ServiceExplainer: String, CaseIterable, Equatable, Sendable {
    /// First install.
    case install
    /// A classic install (an administrator script, Pulse 1.2 and earlier) runs:
    /// replace it with the app's service.
    case migrate
    /// The service is approved but macOS no longer runs it (or the approval was
    /// turned off): register it again, which asks for approval again.
    case reapprove
}

/// What to do when macOS refuses to register or unregister Pulse.
///
/// macOS records where an app was when it was first registered, and the cdhash
/// of that build (Pulse has no Team ID to be recognised by). It then accepts
/// any build at that place, and that exact build anywhere. An updated Pulse at
/// another place is neither: every call fails with "Operation not permitted".
/// Deleting the recorded copy is not enough at once: macOS drops the record of
/// a deleted app when it cleans its list, seen about a minute after a restart.
/// Measured on macOS 27.3 with a throwaway app, and with a development build
/// next to the installed Pulse.
public enum ServiceRefusal {
    public static func describe(_ error: Error) -> String {
        guard (error as NSError).code == Int(EPERM) else { return error.localizedDescription }
        return "macOS still links Pulse to another copy, or to the place where it was first approved. Delete the other copy if there is one, "
            + "restart the Mac, wait a minute and try again. (\(error.localizedDescription))"
    }
}

/// The fan control service as the user sees it.
public enum ServiceStatus: Equatable, Sendable {
    /// No poll yet.
    case checking
    /// The daemon answers. `classic`: installed by an administrator script
    /// (Pulse 1.2 and earlier, or `sudo pulse service install`).
    case running(version: String, kind: DaemonServiceKind)
    case notInstalled
    /// Registered; macOS waits for the switch in System Settings › Login Items.
    case awaitingApproval
    /// Approved a moment ago; the daemon has not answered yet.
    case starting
    /// Approved, yet nothing answers: macOS refuses to run it (the launcher
    /// changed), or it keeps failing. Approving it again fixes the first case.
    case notResponding
    /// This copy of Pulse has no service to install (an ad hoc development build).
    case unavailable

    /// How long an approved service may take to answer before it counts as not responding.
    static let startGrace: TimeInterval = 20

    /// `launchFailed`: launchd gave up launching it (`job state = spawn failed`,
    /// for example Pulse.app moved since the approval): no need to wait.
    static func derive(registration: ServiceRegistration?, daemon: DaemonState, kind: DaemonServiceKind?,
                       enabledFor: TimeInterval?, launchFailed: Bool = false) -> ServiceStatus {
        switch daemon {
        case .connecting:
            return .checking
        case .connected(let version):
            let kind = kind ?? .classic
            // The classic service runs, and the app's waits for approval: the
            // move is half done, say what is left to do.
            if kind == .classic, registration == .requiresApproval { return .awaitingApproval }
            return .running(version: version, kind: kind)
        case .unavailable:
            switch registration {
            case .requiresApproval: return .awaitingApproval
            case .enabled: return launchFailed || (enabledFor ?? 0) >= startGrace ? .notResponding : .starting
            case .notFound: return .unavailable
            case .notRegistered, nil: return .notInstalled
            }
        }
    }

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }
}

/// Installs Pulse's service with macOS's own approval (`SMAppService`), after
/// an explanation; removes it; restarts it; links the `pulse` command through it.
/// No administrator script anywhere.
@MainActor
@Observable
public final class ServiceSetup {
    public private(set) var status: ServiceStatus = .checking
    public private(set) var registration: ServiceRegistration?
    /// The running service's install, for Settings.
    public private(set) var service: DaemonServiceDTO?
    /// The other copy of Pulse that installed the running service, while that
    /// copy exists. This one can't remove or replace it (see `ServiceRefusal`).
    public private(set) var otherCopyPath: String?
    public private(set) var working = false
    public var error: String?

    /// Shows the explanation window; the app sets it (`ServiceExplainerWindowController`).
    /// Its Continue calls `confirm(_:)`; Cancel does nothing.
    @ObservationIgnored public var presentExplainer: (@MainActor (ServiceExplainer) -> Void)?
    /// Polls the daemon again after a change (set by the store).
    @ObservationIgnored var onChange: (@MainActor () async -> Void)?
    @ObservationIgnored let registrar: any ServiceRegistrar
    @ObservationIgnored private let pulseService: (any PulseService)?
    @ObservationIgnored private var enabledSince: Date?
    @ObservationIgnored private var lastRegistrationCheck: Date?
    static let classicCheckInterval: TimeInterval = 10
    static let launchCheckInterval: TimeInterval = 2
    @ObservationIgnored private var lastLaunchCheck: (at: Date, failed: Bool)?
    /// Set once the move from a classic install was offered unasked.
    static let migrationOfferedKey = "serviceMigrationOffered"
    /// Where that is remembered; nil never offers unasked (previews, snapshots).
    @ObservationIgnored private let defaults: UserDefaults?

    /// Where this copy of Pulse runs from, to follow it when it moves; nil never
    /// re-registers by itself (previews, snapshots, `swift run`).
    public struct AppHome: Sendable {
        public var path: String
        public var exists: @Sendable (String) -> Bool

        public init(path: String, exists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) {
            self.path = path
            self.exists = exists
        }

        /// This app bundle; nil outside one.
        public static var current: AppHome? {
            let path = Bundle.main.bundlePath
            return path.hasSuffix(".app") ? AppHome(path: path) : nil
        }
    }
    @ObservationIgnored private let home: AppHome?
    /// The service was re-registered from here once this launch.
    @ObservationIgnored private var followedMove = false

    public init(registrar: any ServiceRegistrar, service: (any PulseService)? = nil, defaults: UserDefaults? = nil,
                home: AppHome? = nil) {
        self.registrar = registrar
        self.pulseService = service
        self.defaults = defaults
        self.home = home
    }

    /// The real one, on the store's service.
    public static func live(service: any PulseService) -> ServiceSetup {
        ServiceSetup(registrar: AppServiceRegistrar(), service: service, defaults: .standard, home: .current)
    }

    /// Fixed states for previews, snapshots and tests.
    public static func preview(_ registration: ServiceRegistration = .enabled, service: (any PulseService)? = nil,
                               home: AppHome? = nil) -> ServiceSetup {
        ServiceSetup(registrar: FixedRegistrar(registration), service: service, home: home)
    }

    // MARK: Polling

    /// Called by the store after each poll. Asks macOS for the registration only
    /// when the answer matters: a running app service needs no check.
    func observe(daemon: DaemonState, service: DaemonServiceDTO?, now: Date = Date()) {
        let kind = daemon.isConnected ? (service?.kind ?? .classic) : nil
        var registration = self.registration
        // A classic daemon runs the fans: its move only needs an occasional look.
        let due = kind != .classic || lastRegistrationCheck.map { now.timeIntervalSince($0) >= Self.classicCheckInterval } ?? true
        if daemon != .connecting, kind != .app, due {
            registration = registrar.status()
            lastRegistrationCheck = now
        }
        if registration == .enabled, !daemon.isConnected {
            if enabledSince == nil { enabledSince = now }
        } else {
            enabledSince = nil
        }
        let otherCopy = kind == .app ? otherCopy(of: service) : nil
        if otherCopy != otherCopyPath { otherCopyPath = otherCopy }
        let next = ServiceStatus.derive(registration: registration, daemon: daemon, kind: kind,
                                        enabledFor: enabledSince.map { now.timeIntervalSince($0) },
                                        launchFailed: enabledSince != nil && launchFailed(now: now))
        if registration != self.registration { self.registration = registration }
        if next != status { status = next }
        let running = daemon.isConnected ? (service ?? DaemonServiceDTO(kind: .classic)) : nil
        if running != self.service { self.service = running }
        offerMigrationOnce()
        followMoveOnce()
    }

    /// Pulse.app moved (or its old copy was deleted) since the service was
    /// approved: macOS still points the service at the old place, and its next
    /// start would fail ("spawn failed"). Re-registering from here keeps the
    /// approval: no window, the fans with macOS for about a second. Only when
    /// the old copy is gone, so two copies never take the service from each other.
    private func followMoveOnce() {
        guard !followedMove, !working, let home, case .running(_, .app) = status,
              let registered = service?.appBundlePath,
              Self.samePath(registered, home.path) == false, !home.exists(registered) else { return }
        followedMove = true
        Task {
            working = true
            let result = await Self.registerAfresh(registrar, forget: true)
            switch result {
            case .success(let registration): self.registration = registration
            case .failure(let failure): error = "Pulse moved, and macOS did not follow it: \(failure.localizedDescription). Click Restart, then Approve Again."
            }
            lastLaunchCheck = nil
            working = false
            await onChange?()
        }
    }

    private func otherCopy(of service: DaemonServiceDTO?) -> String? {
        guard let home, let registered = service?.appBundlePath,
              !Self.samePath(registered, home.path), home.exists(registered) else { return nil }
        return registered
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).standardizedFileURL.resolvingSymlinksInPath().path
            == URL(fileURLWithPath: b).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Asks launchd at most every `launchCheckInterval`, and only while an
    /// approved service does not answer.
    private func launchFailed(now: Date) -> Bool {
        if let lastLaunchCheck, now.timeIntervalSince(lastLaunchCheck.at) < Self.launchCheckInterval {
            return lastLaunchCheck.failed
        }
        let failed = registrar.launchFailed()
        lastLaunchCheck = (now, failed)
        return failed
    }

    /// Pulse 1.2 and earlier installed the service with an administrator script,
    /// and asked for the password unprompted after an update. An updated app shows
    /// the move once by itself, so nobody stays on the old service without knowing;
    /// afterwards the popover notice remains.
    private func offerMigrationOnce() {
        guard suggestedExplainer == .migrate, let defaults, !defaults.bool(forKey: Self.migrationOfferedKey),
              let presentExplainer else { return }
        defaults.set(true, forKey: Self.migrationOfferedKey)
        presentExplainer(.migrate)
    }

    /// What the popover and Settings offer for the current status.
    public var suggestedExplainer: ServiceExplainer? {
        switch status {
        case .notInstalled: .install
        case .running(_, .classic): registration == .notFound ? nil : .migrate
        case .notResponding: .reapprove
        case .checking, .running, .awaitingApproval, .starting, .unavailable: nil
        }
    }

    // MARK: Actions

    /// Shows the explanation first; nothing is asked of macOS before Continue.
    public func begin(_ explainer: ServiceExplainer) {
        error = nil
        presentExplainer?(explainer)
    }

    /// Registrations tried after forgetting the service, and the pause between.
    nonisolated static let registerAttempts = 6
    nonisolated static let registerRetryDelay: Duration = .milliseconds(500)

    /// The explanation's Continue: registers the service, then opens System
    /// Settings › Login Items when macOS waits for the approval.
    public func confirm(_ explainer: ServiceExplainer) async {
        working = true
        error = nil
        // Registering again does nothing for an approved service: it has to be
        // forgotten first. Also when it is approved but its Continue is still
        // offered (a move from a classic install whose new service never
        // started: launchd lost its app after the bundle was replaced); macOS
        // keeps the approval.
        let forget = explainer == .reapprove || registrar.status() == .enabled
        let result = await Self.registerAfresh(registrar, forget: forget)
        switch result {
        case .success(let registration):
            self.registration = registration
            lastLaunchCheck = nil
            if registration == .requiresApproval { registrar.openLoginItems() }
        case .failure(let failure):
            error = "macOS did not register the service: \(ServiceRefusal.describe(failure))"
        }
        working = false
        await onChange?()
    }

    /// Registers the service, after forgetting it when `forget`. Right after
    /// `unregister`, macOS can still refuse the new registration ("Job is not
    /// allowed to bootstrap", measured 6 ms after): try again for a few seconds.
    nonisolated private static func registerAfresh(_ registrar: any ServiceRegistrar, forget: Bool) async -> Result<ServiceRegistration, Error> {
        await Task.detached {
            do {
                if forget { try? await registrar.unregister() }
                var attempt = 1
                while true {
                    do {
                        try registrar.register()
                        break
                    } catch where forget && attempt < registerAttempts {
                        attempt += 1
                        try? await Task.sleep(for: registerRetryDelay)
                    }
                }
                return .success(registrar.status())
            } catch {
                return .failure(error)
            }
        }.value
    }

    public func openLoginItems() {
        registrar.openLoginItems()
    }

    /// Stops and removes the service: macOS takes the fans back. No password.
    public func uninstall() async {
        if status.isRunning, let otherCopyPath {
            error = "This service was installed by the copy of Pulse in \(otherCopyPath). Uninstall it from that copy."
            return
        }
        working = true
        error = nil
        let registrar = self.registrar
        do {
            try await Task.detached { try await registrar.unregister() }.value
            registration = registrar.status()
        } catch {
            self.error = "The service was not removed: \(ServiceRefusal.describe(error))"
        }
        working = false
        await onChange?()
    }

    // MARK: Uninstall completely

    /// Removes Pulse from this Mac, except the app itself (`finishRemoval`).
    /// The service, as root, hands the fans back and deletes the config, the
    /// `pulse` link and its files; macOS then forgets the service (no password).
    /// Returns the Terminal commands for what could not be removed, for example
    /// with a service older than 1.3 or one that does not answer.
    public func removeEverythingButTheApp() async -> [String] {
        working = true
        error = nil
        var leftovers: [String] = []
        var rootPartDone = false
        if let pulseService, status.isRunning {
            do {
                let result = try await Task.detached { try pulseService.removePulse() }.value
                rootPartDone = true
                leftovers += result.failed.map { "sudo rm -rf '\($0.components(separatedBy: ": ").first ?? $0)'" }
            } catch {
                rootPartDone = false
            }
        }
        if !rootPartDone {
            leftovers += Self.manualRemovalCommands(
                classicInstalled: FileManager.default.fileExists(atPath: ProductIdentity.launchDaemonPlistPath))
        }
        let registrar = self.registrar
        if [.enabled, .requiresApproval].contains(registrar.status()) {
            try? await Task.detached { try await registrar.unregister() }.value
            registration = registrar.status()
        }
        working = false
        return leftovers
    }

    /// What a person runs in Terminal when the service could not clean up itself.
    static func manualRemovalCommands(classicInstalled: Bool) -> [String] {
        let label = DaemonServiceKind.classic.machServiceName
        let config = (ProductIdentity.configPath as NSString).deletingLastPathComponent
        var commands = [
            "sudo launchctl bootout system/\(label)",
            "sudo rm -f \(ProductIdentity.launchDaemonPlistPath) \(ProductIdentity.installedHelperPath)",
        ]
        if !classicInstalled { commands.removeAll() }
        commands += [
            "sudo rm -rf \(config) \(ProductIdentity.launcherStagingDirectory)",
            "sudo rm -f \(ProductIdentity.cliLinkPath)",
        ]
        return commands
    }

    /// Restarts the app's service, so it runs this copy's `pulsed`.
    public func restart() async {
        guard let pulseService else { return }
        working = true
        error = nil
        do {
            try await Task.detached { try pulseService.restartService() }.value
            // It exits after replying; launchd starts it again within seconds.
            try? await Task.sleep(for: .seconds(3))
        } catch {
            self.error = "The service did not restart: \(error.localizedDescription)"
        }
        working = false
        await onChange?()
    }

    /// Links /usr/local/bin/pulse to this app's CLI, through the service (root).
    @discardableResult
    public func installCommandLineTool() async -> Bool {
        guard let pulseService else { return false }
        working = true
        error = nil
        defer { working = false }
        do {
            _ = try await Task.detached { try pulseService.installCommandLineTool() }.value
            return true
        } catch {
            self.error = "The \(ProductIdentity.cliName) command was not installed: \(error.localizedDescription)"
            return false
        }
    }
}

/// A registrar stuck in one state, which `register` and `unregister` move like
/// macOS would. For previews, snapshots and tests.
public final class FixedRegistrar: ServiceRegistrar, @unchecked Sendable {
    private let lock = NSLock()
    private var state: ServiceRegistration
    private var calls: [String] = []

    public init(_ state: ServiceRegistration) { self.state = state }

    /// What was asked, in order: "register", "unregister", "openLoginItems".
    public var log: [String] { lock.withLock { calls } }

    public func set(_ registration: ServiceRegistration) { lock.withLock { state = registration } }
    private var spawnFails = false
    /// Plays launchd giving up on the service (Pulse.app moved since the approval).
    public func setLaunchFails(_ fails: Bool) { lock.withLock { spawnFails = fails } }
    public func launchFailed() -> Bool { lock.withLock { spawnFails } }
    public func status() -> ServiceRegistration { lock.withLock { state } }

    public func register() throws {
        try lock.withLock {
            calls.append("register")
            if state == .notFound { throw InstallerError("Not found.") }
            if state == .notRegistered { state = .requiresApproval }
        }
    }

    public func unregister() async throws {
        lock.withLock {
            calls.append("unregister")
            if state != .notFound { state = .notRegistered }
        }
    }

    public func openLoginItems() { lock.withLock { calls.append("openLoginItems") } }
}
