import Foundation
import ProductIdentity

/// How `pulsed` was installed, which decides its launchd label and mach service.
public enum DaemonServiceKind: String, Codable, Equatable, Sendable {
    /// Registered by Pulse.app with `SMAppService` and approved in System
    /// Settings › Login Items; runs the app's own `pulsed` through the launcher.
    case app
    /// `sudo pulse service install` (the `pulse-cli` formula, and Pulse.app up to
    /// 1.2): a copy in /Library/PrivilegedHelperTools and a plist in /Library/LaunchDaemons.
    case classic

    /// The launchd label, which is also the mach service name.
    public var machServiceName: String {
        switch self {
        case .app: ProductIdentity.appServiceLabel
        case .classic: ProductIdentity.machServiceName
        }
    }

    /// The kind `pulsed` runs as, from its arguments (the app's plist passes
    /// `ProductIdentity.appServiceArgument`).
    public static func fromArguments(_ arguments: [String]) -> DaemonServiceKind {
        arguments.dropFirst().contains(ProductIdentity.appServiceArgument) ? .app : .classic
    }

    /// For people: who installed the service.
    public var title: String {
        switch self {
        case .app: "Pulse.app (System Settings › Login Items)"
        case .classic: "\(ProductIdentity.cliName) service install"
        }
    }
}

/// The running daemon's install, in telemetry and `service status`. Absent from
/// daemons before 1.3, which were all classic installs.
public struct DaemonServiceDTO: Codable, Equatable, Sendable {
    public var kind: DaemonServiceKind
    /// The app bundle the launcher started `pulsed` from (app installs only).
    public var appBundlePath: String?

    public init(kind: DaemonServiceKind, appBundlePath: String? = nil) {
        self.kind = kind
        self.appBundlePath = appBundlePath
    }
}

/// `installCommandLineTool`: where the link was made.
public struct CommandLineToolDTO: Codable, Equatable, Sendable {
    public var linkPath: String
    public var target: String

    public init(linkPath: String, target: String) {
        self.linkPath = linkPath
        self.target = target
    }
}

/// `removePulse`: what the service removed before going away, and what it could not.
public struct RemovalDTO: Codable, Equatable, Sendable {
    public var removed: [String]
    public var failed: [String]

    public init(removed: [String] = [], failed: [String] = []) {
        self.removed = removed
        self.failed = failed
    }
}
