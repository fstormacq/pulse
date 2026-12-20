import Darwin
import Foundation
import ProductIdentity
import PulseProtocol

// Not exported to Swift by the Darwin module; part of libSystem since macOS 10.0.
@_silgen_name("bootstrap_look_up")
private func bootstrapLookUp(_ bootstrapPort: mach_port_t, _ name: UnsafePointer<CChar>,
                             _ servicePort: UnsafeMutablePointer<mach_port_t>) -> kern_return_t

/// Which of the two installs a client talks to, and how to tell them apart.
///
/// Pulse.app's service (`SMAppService`) and the classic one (`sudo pulse service
/// install`) use different labels and mach services, so they never collide in
/// launchd. Only one should run at a time: the app's service removes the classic
/// one when it starts, and `pulse service install` refuses while the app's is loaded.
public enum DaemonEndpoint {
    /// True when launchd advertises `name`: the job is loaded (an approved app
    /// service, or a classic plist that was bootstrapped), running or not.
    public static func isRegistered(_ name: String) -> Bool {
        // The task's bootstrap port, without the `bootstrap_port` global (shared mutable state).
        var bootstrap: mach_port_t = 0
        guard task_get_special_port(mach_task_self_, TASK_BOOTSTRAP_PORT, &bootstrap) == KERN_SUCCESS else { return false }
        defer { mach_port_deallocate(mach_task_self_, bootstrap) }
        var port: mach_port_t = 0
        let result = name.withCString { bootstrapLookUp(bootstrap, $0, &port) }
        guard result == KERN_SUCCESS else { return false }
        mach_port_deallocate(mach_task_self_, port)
        return true
    }

    /// The service to connect to: the app's when it is loaded, otherwise the
    /// classic one (also the default when neither is, for the error messages).
    public static func preferredKind(isRegistered: (String) -> Bool = isRegistered) -> DaemonServiceKind {
        isRegistered(DaemonServiceKind.app.machServiceName) ? .app : .classic
    }
}

/// What is installed on this Mac, for `pulse doctor`, `pulse service status`
/// and `pulse service install`.
public struct DaemonInstallations: Equatable, Sendable {
    /// /Library/LaunchDaemons/com.stormacq.pulse.daemon.plist exists.
    public var classicInstalled: Bool
    /// launchd has the app's service loaded (approved in Login Items).
    public var appServiceLoaded: Bool

    public init(classicInstalled: Bool, appServiceLoaded: Bool) {
        self.classicInstalled = classicInstalled
        self.appServiceLoaded = appServiceLoaded
    }

    public static func detect(
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        isRegistered: (String) -> Bool = DaemonEndpoint.isRegistered
    ) -> DaemonInstallations {
        DaemonInstallations(
            classicInstalled: fileExists(ProductIdentity.launchDaemonPlistPath),
            appServiceLoaded: isRegistered(DaemonServiceKind.app.machServiceName)
        )
    }

    /// The install clients use: the app's wins (it removes the classic one at start).
    public var active: DaemonServiceKind? {
        if appServiceLoaded { return .app }
        return classicInstalled ? .classic : nil
    }

    /// Both are present: the app's service has not started since the classic
    /// one was installed (it removes it at start).
    public var conflicting: Bool { classicInstalled && appServiceLoaded }

    /// One line for people.
    public var summary: String {
        switch (appServiceLoaded, classicInstalled) {
        case (true, false): "managed by \(DaemonServiceKind.app.title)"
        case (false, true): "installed with '\(DaemonServiceKind.classic.title)' (\(ProductIdentity.launchDaemonPlistPath))"
        case (true, true): "both Pulse.app's service and a '\(DaemonServiceKind.classic.title)' install are present; the app's removes the other when it starts"
        case (false, false): "not installed"
        }
    }
}

/// The few fields of `launchctl print system/<label>` that explain a service that
/// does not answer. The format is not an API: every field is optional.
public struct LaunchdJobInfo: Equatable, Sendable {
    public var state: String?
    public var pid: Int?
    public var lastExitCode: String?

    public init(state: String? = nil, pid: Int? = nil, lastExitCode: String? = nil) {
        self.state = state
        self.pid = pid
        self.lastExitCode = lastExitCode
    }

    /// Top-level `key = value` lines only (one tab of indentation).
    public static func parse(_ output: String) -> LaunchdJobInfo {
        var info = LaunchdJobInfo()
        for line in output.split(separator: "\n") {
            guard line.hasPrefix("\t"), !line.hasPrefix("\t\t") else { continue }
            let parts = line.dropFirst().split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "state": info.state = parts[1]
            case "pid": info.pid = Int(parts[1])
            case "last exit code": info.lastExitCode = parts[1]
            default: break
            }
        }
        return info
    }

    /// Exit 78 with "needs LWCR update" (or `spawn failed`): macOS refuses to run the
    /// approved launcher because its binary changed. Approving it again fixes it.
    public var needsApproval: Bool {
        guard let lastExitCode else { return false }
        return lastExitCode.hasPrefix("78") || lastExitCode.localizedCaseInsensitiveContains("LWCR")
            || lastExitCode.localizedCaseInsensitiveContains("spawn failed")
    }

    /// `launchctl print system/<label>`, readable without root; nil when not loaded.
    public static func read(label: String) -> LaunchdJobInfo? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "system/\(label)"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }
}
