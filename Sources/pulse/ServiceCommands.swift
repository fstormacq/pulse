import ArgumentParser
import Darwin
import Foundation
import ProductIdentity
import PulseClient
import PulseProtocol

// `pulse service …`: install, remove and inspect the fan control service.

struct ServiceCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "service",
        abstract: "Install, remove and check the fan control service (\(ProductIdentity.daemonName)).",
        subcommands: [ServiceInstall.self, ServiceUninstall.self, ServiceRestart.self, ServiceStatus.self, ServiceLogs.self, ServicePlist.self]
    )
}

struct ServiceRestart: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart",
        abstract: "Restart the service and reload its configuration.",
        discussion: """
        Pulse.app's service restarts without a password. A service installed with
        'sudo \(ProductIdentity.cliName) service install' needs sudo.

        Example: \(ProductIdentity.cliName) service restart
        """
    )

    func run() throws {
        let kind = DaemonInstallations.detect().active ?? .classic
        if kind == .app, geteuid() != 0 {
            // The service exits once it has replied; launchd starts it again.
            try withDaemon { try DaemonClient().restartService() }
        } else {
            guard geteuid() == 0 else {
                throw CLIError("This service was installed with 'sudo \(ProductIdentity.cliName) service install': restart it with 'sudo \(ProductIdentity.cliName) service restart'. Only Pulse.app's service restarts without sudo.")
            }
            try runProcess("/bin/launchctl", ["kickstart", "-k", "system/\(kind.machServiceName)"])
        }
        print("\(ProductIdentity.daemonName) restarted.")
    }
}

struct ServiceStatus: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status",
        abstract: "Is the service running? Version, who installed it, last error.",
        discussion: "Example: \(ProductIdentity.cliName) service status")

    @Flag(name: .long, help: "Print machine-readable JSON.")
    var json = false

    func run() throws {
        let client = DaemonClient()
        let status: DaemonStatusDTO
        let ping: PingDTO
        do {
            status = try client.getDaemonStatus()
            ping = try client.ping()
        } catch let error as PulseClientError {
            // Not running is a status, not a usage error: say what is installed.
            if json { throw CLIError(error.localizedDescription) }
            let installs = DaemonInstallations.detect()
            print("\(ProductIdentity.daemonName): not running")
            print("  installed: \(installs.appServiceLoaded ? DaemonServiceKind.app.title : installs.classicInstalled ? DaemonServiceKind.classic.title : "no")")
            print("  \(error.localizedDescription)")
            throw ExitCode.failure
        }
        if json {
            print(try CLIJSON.encodeString(status))
            return
        }
        print("\(ProductIdentity.daemonName) \(ping.version): running")
        print("  installed by: \(Self.installedBy(status.service, installs: DaemonInstallations.detect()))")
        print("  config: \(status.configPath)")
        if let error = status.lastError { print("  last error: \(error)") }
    }

    /// The running daemon's install (daemons before 1.3 report none: classic),
    /// plus a warning when the other one is present too.
    static func installedBy(_ service: DaemonServiceDTO?, installs: DaemonInstallations) -> String {
        let kind = service?.kind ?? .classic
        var text = kind.title
        if kind == .app, let bundle = service?.appBundlePath { text += ", from \(bundle)" }
        if installs.conflicting {
            text += kind == .app
                ? "; a '\(DaemonServiceKind.classic.title)' install is also present and is removed when the service restarts"
                : "; Pulse.app's service is also loaded"
        }
        return text
    }
}

/// Prints the launchd property list of either install, for the app's build
/// (`Contents/Library/LaunchDaemons`) and for checks. Hidden: not for users.
struct ServicePlist: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "plist",
        abstract: "Print the LaunchDaemon property list.",
        shouldDisplay: false
    )

    @Flag(name: .long, help: "The property list Pulse.app registers with SMAppService.")
    var appService = false

    func run() throws {
        print(try appService ? ServiceInstall.appServicePlist() : ServiceInstall.plist(), terminator: "")
    }
}

struct ServiceLogs: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "logs",
        abstract: "Show the service's recent log messages.",
        discussion: "Example: \(ProductIdentity.cliName) service logs --last 10m")

    @Option(name: .long, help: "How far back to look, e.g. 10m, 1h, 2d.")
    var last: String = "1h"

    func run() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = [
            "show",
            "--last", last,
            "--predicate", "subsystem == \"\(ProductIdentity.logSubsystem)\"",
            "--style", "compact",
            "--info"
        ]
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw CLIError("log show exited with status \(process.terminationStatus); check the --last value (e.g. 10m, 1h, 2d).")
        }
    }
}

struct ServiceInstall: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install", abstract: "Install the fan control service without the app (needs sudo).",
        discussion: "Example: sudo \(ProductIdentity.cliName) service install")

    func run() throws {
        guard geteuid() == 0 else {
            throw CLIError("Run it as root: sudo \(ProductIdentity.cliName) service install")
        }
        if let refusal = Self.refusal(DaemonInstallations.detect()) {
            throw CLIError(refusal)
        }

        let source = try Self.currentDaemonPath()
        try Self.validateHelperDirectory(URL(fileURLWithPath: "/"))
        try Self.validateHelperDirectory(URL(fileURLWithPath: "/Library"))
        try Self.installHelper(from: URL(fileURLWithPath: source), to: URL(fileURLWithPath: Self.installedHelperPath))
        let plist = try Self.plist()
        try plist.write(toFile: Self.plistPath, atomically: true, encoding: .utf8)
        try runProcess("/bin/chmod", ["0644", Self.plistPath])
        try runProcess("/usr/sbin/chown", ["root:wheel", Self.plistPath])
        try reloadLaunchDaemon(label: PulseProtocolInfo.machServiceName, plistPath: Self.plistPath)
        print("Installed \(ProductIdentity.daemonName) at \(Self.installedHelperPath)")
        printFanControlConflictWarning()
    }

    /// Pulse.app's service drives the fans already: a classic install next to it
    /// would fight it, and the app's service would remove it at its next start.
    static func refusal(_ installs: DaemonInstallations) -> String? {
        guard installs.appServiceLoaded else { return nil }
        return """
        Pulse.app already runs the fan control service (approved in System Settings › Login Items).
        Manage it in Pulse › Settings › Service. To use the command line only, uninstall it there first.
        """
    }

    static let plistPath = ProductIdentity.launchDaemonPlistPath
    /// Seconds launchd waits at least between two launches of the daemon.
    static let throttleInterval = 2
    static let installedHelperPath = ProductIdentity.installedHelperPath

    static func installHelper(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            guard errno == ENOENT else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
            guard lstat(directory.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        }
        try validateHelperDirectory(directory)
        // Source ACLs can grant write access before they are cleared.
        let stagingDirectory = directory.appendingPathComponent(".\(ProductIdentity.daemonName)-\(UUID().uuidString)")
        try manager.createDirectory(at: stagingDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stagingDirectory) }
        let staging = stagingDirectory.appendingPathComponent(ProductIdentity.daemonName)
        try manager.copyItem(at: source.resolvingSymlinksInPath(), to: staging)
        guard lstat(staging.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw CLIError("The \(ProductIdentity.daemonName) helper must be a regular file.")
        }
        guard let emptyACL = acl_init(0) else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { acl_free(UnsafeMutableRawPointer(emptyACL)) }
        guard acl_set_file(staging.path, ACL_TYPE_EXTENDED, emptyACL) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try manager.setAttributes([
            .ownerAccountID: NSNumber(value: geteuid()),
            .groupOwnerAccountID: NSNumber(value: geteuid() == 0 ? 0 : getegid()),
            .posixPermissions: 0o755
        ], ofItemAtPath: staging.path)
        guard rename(staging.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func validateHelperDirectory(_ directory: URL) throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw CLIError("Helper directory must be owned by the installing user and must not be writable by other users or groups.")
        }
        guard let acl = acl_get_file(directory.path, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        guard acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == -1 else {
            throw CLIError("Helper directory must not have extended ACLs: \(directory.path)")
        }
    }

    private static func currentDaemonPath() throws -> String {
        guard
            let executable = currentExecutablePath(),
            let path = daemonPath(
                besideExecutable: executable,
                fileExists: { FileManager.default.isExecutableFile(atPath: $0) }
            )
        else {
            throw CLIError("Could not find \(ProductIdentity.daemonName) next to the current \(ProductIdentity.cliName) executable.")
        }
        return path
    }

    static func plist() throws -> String {
        let values: [String: Any] = [
            "Label": PulseProtocolInfo.machServiceName,
            "ProgramArguments": [installedHelperPath],
            "MachServices": [PulseProtocolInfo.machServiceName: true],
            "KeepAlive": true,
            "RunAtLoad": true,
            // launchd waits 10 s by default before relaunching a job that
            // exits early; a killed daemon leaves the fans where they were
            // until the next one starts. Its startup is cheap (open the SMC,
            // read the config, hand back leftover fans), so 2 s bounds that
            // gap without making a crash loop costly.
            "ThrottleInterval": ServiceInstall.throttleInterval
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        return String(decoding: data, as: UTF8.self)
    }

    /// The property list Pulse.app registers with `SMAppService.daemon`, in
    /// `Contents/Library/LaunchDaemons`. launchd runs the stable launcher
    /// (`BundleProgram`), which checks and runs the app's `pulsed`. Keep it the
    /// same from one release to the next, like the launcher.
    static func appServicePlist() throws -> String {
        let label = DaemonServiceKind.app.machServiceName
        let values: [String: Any] = [
            "Label": label,
            "BundleProgram": "Contents/MacOS/\(ProductIdentity.launcherName)",
            "ProgramArguments": [ProductIdentity.launcherName, ProductIdentity.appServiceArgument],
            "MachServices": [label: true],
            "AssociatedBundleIdentifiers": [ProductIdentity.appBundleIdentifier],
            "KeepAlive": true,
            "RunAtLoad": true,
            // As for the classic install (see `plist()`).
            "ThrottleInterval": ServiceInstall.throttleInterval
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        return String(decoding: data, as: UTF8.self)
    }
}

struct ServiceUninstall: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "uninstall", abstract: "Remove the service and give the fans back to macOS (needs sudo).",
        discussion: "Example: sudo \(ProductIdentity.cliName) service uninstall")

    func run() throws {
        guard geteuid() == 0 else {
            throw CLIError("Run it as root: sudo \(ProductIdentity.cliName) service uninstall")
        }

        let installs = DaemonInstallations.detect()
        if installs.appServiceLoaded && !installs.classicInstalled {
            print("""
            The service is managed by Pulse.app: uninstall it in Pulse › Settings › Service.
            There is no '\(ProductIdentity.cliName) service install' service to remove.
            """)
            return
        }
        // The connection must be resumed for the restore calls to be delivered; if the
        // daemon is already gone they fail fast via the error handler and are ignored.
        // Not when the app's service is loaded: the client would talk to it instead.
        if !installs.appServiceLoaded {
            let client = DaemonClient()
            _ = try? client.setFanAuto(index: nil)
            _ = try? client.setChargingEnabled(true)
            _ = try? client.setAdapterEnabled(true)
        }
        // Current identifier plus the pre-0.1.2 legacy one (dev.smctl.*).
        for plistPath in [ServiceInstall.plistPath] + ProductIdentity.legacyLaunchDaemonPlistPaths {
            _ = try? runProcess("/bin/launchctl", ["bootout", "system", plistPath])
            if FileManager.default.fileExists(atPath: plistPath) {
                try FileManager.default.removeItem(atPath: plistPath)
            }
        }
        if FileManager.default.fileExists(atPath: ServiceInstall.installedHelperPath) {
            try FileManager.default.removeItem(atPath: ServiceInstall.installedHelperPath)
        }
        print("Uninstalled \(ProductIdentity.daemonName) and restored fans plus charging/adapter power when supported.")
    }
}
