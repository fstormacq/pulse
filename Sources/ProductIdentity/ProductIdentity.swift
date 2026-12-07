/// Every name, identifier and path that ties the build to a specific product.
///
/// Keeping them in one dependency-free module lets downstream forks rebrand the
/// CLI, daemon, XPC service, config location and log subsystem by editing this
/// file alone, which keeps merges from upstream conflict-free.
public enum ProductIdentity {
    /// Name of the CLI executable, as typed by the user.
    public static let cliName = "pulse"
    /// Name of the privileged daemon executable.
    public static let daemonName = "pulsed"
    /// Reverse-DNS prefix used for the log subsystem and dispatch queue labels.
    public static let reverseDNS = "com.stormacq.pulse"
    /// Bundle identifier of Pulse.app.
    public static let appBundleIdentifier = reverseDNS
    /// XPC mach service name of the classic install (`sudo pulse daemon install`,
    /// and Pulse.app up to 1.2); also its LaunchDaemon label and installed helper name.
    public static let machServiceName = "\(reverseDNS).daemon"
    /// Unified logging subsystem shared by the CLI and the daemon.
    public static let logSubsystem = reverseDNS
    /// Root-owned daemon configuration file.
    public static let configPath = "/etc/pulse/config.toml"
    /// LaunchDaemon property list installed by `daemon install`.
    public static let launchDaemonPlistPath = "/Library/LaunchDaemons/\(machServiceName).plist"
    /// Root-owned copy of the daemon executable that launchd runs.
    public static let installedHelperPath = "/Library/PrivilegedHelperTools/\(machServiceName)"
    /// The service Pulse.app registers with `SMAppService` (approved once in System
    /// Settings › Login Items). Its own label and mach service: the classic job
    /// keeps `machServiceName`, so the two can never claim the same name.
    public static let appServiceLabel = "\(reverseDNS).service"
    /// Its property list, in `Pulse.app/Contents/Library/LaunchDaemons`.
    public static let appServicePlistName = "\(appServiceLabel).plist"
    /// Passed to `pulsed` by that property list: listen on `appServiceLabel` and
    /// remove the classic install at start.
    public static let appServiceArgument = "--app-service"
    /// Set by the launcher for `pulsed`: the app bundle it was started from.
    public static let appBundleEnvironment = "\(environmentPrefix)_APP_BUNDLE"

    // The stable launcher. macOS pins the exact binary that `SMAppService`
    // approved, so `pulse-launcher` never changes between releases: it copies
    // `pulsed` out of the app, checks its signature and runs it. The values below
    // are compiled into the committed launcher (packaging/launcher): changing one
    // needs a new launcher (scripts/signing/build-launcher.sh), and every user then
    // approves the service again.

    /// The launcher's file name, in `Pulse.app/Contents/MacOS`.
    public static let launcherName = "\(cliName)-launcher"
    /// The launcher's code signing identifier.
    public static let launcherSigningIdentifier = "\(reverseDNS).launcher"
    /// `pulsed`'s code signing identifier, which the launcher requires.
    public static let daemonSigningIdentifier = "\(reverseDNS).pulsed"
    /// The CLI's code signing identifier (never accepted by the launcher).
    public static let cliSigningIdentifier = "\(reverseDNS).cli"
    /// Where the launcher finds `pulsed`, relative to the app bundle.
    public static let bundledDaemonRelativePath = "Contents/Helpers/\(daemonName)"
    /// Root-only directory (0700) that receives the checked copy of `pulsed`.
    public static let launcherStagingDirectory = "/Library/PrivilegedHelperTools/\(appServiceLabel)"

    /// The `pulse` command Pulse.app links to its bundled CLI, for Terminal and SSH.
    public static let cliLinkPath = "/usr/local/bin/\(cliName)"

    /// Plists left by older releases, removed on uninstall.
    public static let legacyLaunchDaemonPlistPaths: [String] = []
    /// GitHub API endpoint the daemon polls for update hints.
    public static let latestReleaseAPIURL = "https://api.github.com/repos/fstormacq/pulse/releases/latest"
    /// The user help, opened from the menu bar popover.
    public static let helpURL = "https://github.com/fstormacq/pulse/blob/main/docs/HELP.md"
    /// The latest release, for a manual download.
    public static let releasesURL = "https://github.com/fstormacq/pulse/releases/latest"
    /// Homebrew cask (the app, with the CLI) and formula (CLI and daemon only), in the tap below.
    public static let homebrewCask = "pulse"
    public static let homebrewFormula = "pulse-cli"
    public static let homebrewTap = "fstormacq/tap"
    /// Always the full names in commands: Homebrew's own repository has an unrelated
    /// cask also called "pulse", which a bare `brew … --cask pulse` would pick.
    public static let homebrewCaskFullName = "\(homebrewTap)/\(homebrewCask)"
    public static let homebrewFormulaFullName = "\(homebrewTap)/\(homebrewFormula)"
    /// Prefix of environment variables read by the daemon and passed to alert commands.
    public static let environmentPrefix = "PULSE"
}
