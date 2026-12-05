import Darwin
import Foundation
import os
import ProductIdentity
import PulseProtocol

private let logger = Logger(subsystem: ProductIdentity.logSubsystem, category: "service")

// Pulse.app's service: `pulsed` started by the launcher that `SMAppService`
// registered (see packaging/launcher). It listens on its own mach service,
// removes the classic install when it starts, and restarts itself on request
// so an updated app runs its new `pulsed` without asking for approval again.

/// Decides how this `pulsed` runs, and moves an older install out of the way.
/// Called by the entry point before anything touches the SMC.
public func daemonPrepareService(
    arguments: [String] = CommandLine.arguments,
    environment: [String: String] = ProcessInfo.processInfo.environment
) -> DaemonServiceDTO {
    let kind = DaemonServiceKind.fromArguments(arguments)
    guard kind == .app else { return DaemonServiceDTO(kind: .classic) }
    if geteuid() == 0 {
        for line in ClassicInstallMigration().run() {
            logger.notice("\(line, privacy: .public)")
        }
    }
    let bundle = environment[ProductIdentity.appBundleEnvironment].flatMap { $0.isEmpty ? nil : $0 }
    return DaemonServiceDTO(kind: .app, appBundlePath: bundle)
}

/// Removes the classic install (`/Library/PrivilegedHelperTools/com.stormacq.pulse.daemon`
/// and its plist) when Pulse.app's service starts, so the two never drive the fans
/// together. Booting the classic job out sends it SIGTERM, and it hands the fans back
/// to macOS before exiting; `bootout` waits for that. `/etc/pulse` is kept: both
/// installs read the same config.
public struct ClassicInstallMigration {
    var fileExists: (String) -> Bool = { path in
        var info = stat()
        return lstat(path, &info) == 0
    }
    var removeItem: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }
    /// `launchctl` with these arguments; returns its exit status.
    var launchctl: ([String]) -> Int32 = { arguments in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }

    public init() {}

    init(fileExists: @escaping (String) -> Bool, removeItem: @escaping (String) throws -> Void,
         launchctl: @escaping ([String]) -> Int32) {
        self.fileExists = fileExists
        self.removeItem = removeItem
        self.launchctl = launchctl
    }

    /// What it did, one line each, for the log. Every step is best effort: a
    /// failure is logged and the service starts anyway.
    @discardableResult
    public func run() -> [String] {
        var done: [String] = []
        let label = DaemonServiceKind.classic.machServiceName
        // `print` succeeds when the job is loaded, whether its plist is still there or not.
        if launchctl(["print", "system/\(label)"]) == 0 {
            let status = launchctl(["bootout", "system/\(label)"])
            done.append(status == 0 ? "Stopped the classic service \(label); it handed the fans back to macOS"
                                    : "Could not stop the classic service \(label) (launchctl \(status))")
        }
        for plist in ProductIdentity.legacyLaunchDaemonPlistPaths where fileExists(plist) {
            _ = launchctl(["bootout", "system", plist])
        }
        for path in [ProductIdentity.launchDaemonPlistPath] + ProductIdentity.legacyLaunchDaemonPlistPaths
            + [ProductIdentity.installedHelperPath] where fileExists(path) {
            do {
                try removeItem(path)
                done.append("Removed \(path)")
            } catch {
                done.append("Could not remove \(path): \(error.localizedDescription)")
            }
        }
        return done
    }
}

/// Links /usr/local/bin/pulse to the CLI inside the app bundle the service runs
/// from. Only ever points the link at that bundle, never at a path a client
/// chooses, and never replaces a file that is not a symbolic link.
struct CommandLineToolLink {
    var linkPath = ProductIdentity.cliLinkPath

    func install(appBundlePath: String?) throws -> CommandLineToolDTO {
        guard let appBundlePath, appBundlePath.hasSuffix(".app") else {
            throw DaemonError.unsupported("This service was not started from Pulse.app.")
        }
        let target = URL(fileURLWithPath: appBundlePath).appendingPathComponent("Contents/Helpers/\(ProductIdentity.cliName)").path
        guard FileManager.default.isExecutableFile(atPath: target) else {
            throw DaemonError.unsupported("\(target) was not found.")
        }
        let directory = (linkPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        var info = stat()
        if lstat(linkPath, &info) == 0, info.st_mode & S_IFMT != S_IFLNK {
            throw DaemonError.unsupported("\(linkPath) exists and is not a link; remove it first.")
        }
        // A new link renamed over the old one: never a moment without a command.
        let staging = "\(directory)/.\(ProductIdentity.cliName)-\(UUID().uuidString)"
        guard symlink(target, staging) == 0 else { throw DaemonError.unsupported("symlink: \(String(cString: strerror(errno)))") }
        guard rename(staging, linkPath) == 0 else {
            let message = String(cString: strerror(errno))
            unlink(staging)
            throw DaemonError.unsupported("rename: \(message)")
        }
        return CommandLineToolDTO(linkPath: linkPath, target: target)
    }
}

/// What "Uninstall Pulse completely" removes as root. Paths are fixed by
/// ProductIdentity: a client never chooses what gets deleted. The `pulse` link
/// goes only when it points at a CLI inside an app bundle, never a Homebrew
/// formula or a file someone put there.
struct PulseRemoval {
    var configDirectory = (ProductIdentity.configPath as NSString).deletingLastPathComponent
    var cliLinkPath = ProductIdentity.cliLinkPath
    var stagingDirectory = ProductIdentity.launcherStagingDirectory
    var classicFiles = [ProductIdentity.launchDaemonPlistPath, ProductIdentity.installedHelperPath]
        + ProductIdentity.legacyLaunchDaemonPlistPaths
    var removeItem: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }

    func run(kind: DaemonServiceKind) -> RemovalDTO {
        var result = RemovalDTO()
        func remove(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0 else { return }
            do {
                try removeItem(path)
                result.removed.append(path)
            } catch {
                result.failed.append("\(path): \(error.localizedDescription)")
            }
        }
        remove(configDirectory)
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: cliLinkPath),
           target.hasSuffix(".app/Contents/Helpers/\(ProductIdentity.cliName)") {
            remove(cliLinkPath)
        }
        // Pulse.app's service runs from this copy: deleting it leaves the running
        // process alone, and `unregister()` (the app, next) stops it.
        remove(stagingDirectory)
        if kind == .classic { classicFiles.forEach(remove) }
        return result
    }
}

extension PulseDaemon {
    /// "Uninstall Pulse completely", the root part: the fans go back to macOS,
    /// then the files root owns. Pulse.app unregisters its service afterwards
    /// (no password); a classic service stops itself, its job and files gone.
    func removePulse() throws -> RemovalDTO {
        restoreHardwareDefaultsBestEffort()
        let result = PulseRemoval().run(kind: service.kind)
        logger.notice("Removed Pulse: \(result.removed.joined(separator: ", "), privacy: .public)")
        if !result.failed.isEmpty {
            logger.error("Could not remove: \(result.failed.joined(separator: ", "), privacy: .public)")
        }
        if service.kind == .classic {
            // After the reply: booting our own job out sends us SIGTERM.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                process.arguments = ["bootout", "system/\(DaemonServiceKind.classic.machServiceName)"]
                try? process.run()
            }
        }
        return result
    }

    /// Hands the fans back and exits; launchd (`KeepAlive`) starts the launcher
    /// again, which runs the app's current `pulsed`. App installs only: a
    /// classic install would only restart its own old copy.
    func restartService() throws {
        guard service.kind == .app else {
            throw DaemonError.unsupported("Only Pulse.app's service restarts on request. Use 'sudo \(ProductIdentity.cliName) daemon restart'.")
        }
        logger.notice("Restart requested (update); handing the fans back and exiting")
        // After the reply has gone out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
            terminate()
        }
    }

    func installCommandLineTool() throws -> CommandLineToolDTO {
        guard service.kind == .app else {
            throw DaemonError.unsupported("Only Pulse.app's service links the \(ProductIdentity.cliName) command.")
        }
        let result = try CommandLineToolLink().install(appBundlePath: service.appBundlePath)
        logger.notice("Linked \(result.linkPath, privacy: .public) to \(result.target, privacy: .public)")
        return result
    }
}

extension XPCService {
    @objc func restartService(withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            try daemon.restartService()
        }
    }

    @objc func removePulse(withReply reply: @escaping (Data?, String?) -> Void) {
        do {
            try authorizeWrite()
            send(try daemon.removePulse(), reply)
        } catch {
            reply(nil, String(describing: error))
        }
    }

    @objc func installCommandLineTool(withReply reply: @escaping (Data?, String?) -> Void) {
        do {
            try authorizeWrite()
            send(try daemon.installCommandLineTool(), reply)
        } catch {
            reply(nil, String(describing: error))
        }
    }
}
