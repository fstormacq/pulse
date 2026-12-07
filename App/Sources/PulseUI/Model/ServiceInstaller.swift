import AppKit
import Foundation
import ProductIdentity
import ServiceManagement

/// `SMAppService.daemon`'s status for Pulse's service.
public enum ServiceRegistration: String, Equatable, Sendable {
    /// Never registered, or unregistered.
    case notRegistered
    /// Registered; macOS waits for the user to turn it on in System Settings ›
    /// Login Items (Touch ID or password).
    case requiresApproval
    /// Approved: launchd runs it. Not a proof that it runs (see `ServiceStatus`).
    case enabled
    /// This build has no service property list (a `swift run` build).
    case notFound
}

/// Registers Pulse's service with macOS. A protocol so tests and snapshots can
/// play every state without touching the system.
/// The last step of "Uninstall Pulse completely", after the service removed
/// what root owns: Pulse stops opening at login, forgets its preferences, moves
/// itself to the Trash and quits. A build that is not an app bundle (`swift run`)
/// is never moved anywhere.
@MainActor
public enum AppRemoval {
    public static func removeAppAndQuit() {
        try? SMAppService.mainApp.unregister()
        if let identifier = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: identifier)
        }
        let bundle = Bundle.main.bundleURL
        guard bundle.pathExtension == "app" else {
            quit()
            return
        }
        NSWorkspace.shared.recycle([bundle]) { _, _ in
            Task { @MainActor in quit() }
        }
    }

    /// Quits from the next turn of the run loop. Called from a task, `terminate`
    /// would wait for `applicationShouldTerminate`'s `.terminateLater`, whose
    /// reply comes from another main-actor task, which cannot run while this
    /// one waits: the app would hang in the menu bar.
    static func quit() {
        NSApplication.shared.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }
}

public protocol ServiceRegistrar: Sendable {
    func status() -> ServiceRegistration
    /// Asks macOS to run the service. The first time, macOS shows a notification
    /// and the status becomes `.requiresApproval`.
    func register() throws
    /// Stops the service (launchd sends it SIGTERM: it hands the fans back to
    /// macOS) and forgets the approval. No password.
    func unregister() async throws
    func openLoginItems()
    /// launchd gave up launching the approved service (`spawn failed`).
    func launchFailed() -> Bool
}

extension ServiceRegistrar {
    public func launchFailed() -> Bool { false }
}

/// The real one: `SMAppService.daemon` with the property list in
/// `Pulse.app/Contents/Library/LaunchDaemons`, which runs the stable launcher.
public struct AppServiceRegistrar: ServiceRegistrar {
    public init() {}

    private var service: SMAppService { .daemon(plistName: ProductIdentity.appServicePlistName) }

    public func status() -> ServiceRegistration {
        let plist = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Library/LaunchDaemons/\(ProductIdentity.appServicePlistName)")
        return Self.registration(service.status, plistInBundle: FileManager.default.fileExists(atPath: plist.path))
    }

    /// macOS answers `.notFound` for a service it has never registered, even with
    /// the property list in the bundle (measured on macOS 27): only a
    /// bundle without it is really "not found".
    static func registration(_ status: SMAppService.Status, plistInBundle: Bool) -> ServiceRegistration {
        switch status {
        case .notRegistered: .notRegistered
        case .requiresApproval: .requiresApproval
        case .enabled: .enabled
        case .notFound: plistInBundle ? .notRegistered : .notFound
        @unknown default: .notRegistered
        }
    }

    public func register() throws {
        do {
            try service.register()
        } catch {
            // The first registration "fails" with "Operation not permitted" while
            // it waits for the user's approval: that is the expected path.
            if status() == .requiresApproval { return }
            throw error
        }
    }

    public func unregister() async throws {
        try await service.unregister()
    }

    public func openLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /// `launchctl print` needs no root for the system domain. Measured after
    /// moving Pulse.app: "spawn failed" 2 s after a restart, where waiting for
    /// the start grace took 20.
    public func launchFailed() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "system/\(ProductIdentity.appServiceLabel)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return Self.spawnFailed(in: output)
    }

    static func spawnFailed(in launchctlPrint: String) -> Bool {
        launchctlPrint.split(separator: "\n").contains {
            $0.trimmingCharacters(in: .whitespaces) == "job state = spawn failed"
        }
    }
}

/// Where the app's helpers are, the `pulse` command, and launch at login.
/// The service itself is `ServiceSetup`'s.
public enum ServiceInstaller {
    public static let cliLinkPath = ProductIdentity.cliLinkPath

    /// `Contents/Helpers` inside the app bundle. During development (swift run),
    /// set PULSE_HELPERS_DIR to the core package's `.build/release`.
    public static var helpersDirectory: URL {
        if let override = ProcessInfo.processInfo.environment["PULSE_HELPERS_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
    }

    public static var bundledCLI: URL {
        helpersDirectory.appendingPathComponent(ProductIdentity.cliName)
    }

    public static var helpersAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: bundledCLI.path)
            && FileManager.default.isExecutableFile(atPath: helpersDirectory.appendingPathComponent(ProductIdentity.daemonName).path)
    }

    /// Where a `pulse` command that runs this app's CLI is found: the link made in
    /// Settings (/usr/local/bin) or the one the Homebrew cask makes (/opt/homebrew/bin).
    static let cliLinkCandidates = [cliLinkPath, "/opt/homebrew/bin/\(ProductIdentity.cliName)"]

    /// The first candidate that resolves to `target`, or nil.
    static func linkedCLIPath(
        candidates: [String] = cliLinkCandidates,
        target: String = bundledCLI.path,
        resolve: (String) -> String? = { path in
            FileManager.default.fileExists(atPath: path) ? URL(fileURLWithPath: path).resolvingSymlinksInPath().path : nil
        }
    ) -> String? {
        let resolvedTarget = resolve(target) ?? target
        return candidates.first { resolve($0) == resolvedTarget }
    }

    /// The `pulse` command in the PATH that runs this app's CLI, if any.
    public static var installedCLILink: String? { linkedCLIPath() }

    public static var cliLinkInstalled: Bool { installedCLILink != nil }

    // MARK: Launch at login

    public static var launchesAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static func setLaunchesAtLogin(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

public struct InstallerError: LocalizedError {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
