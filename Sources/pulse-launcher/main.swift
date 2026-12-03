// pulse-launcher: the program Pulse.app registers with SMAppService.
//
// macOS approves the service once (System Settings › Login Items) and then pins
// the exact binary it runs. This launcher is that binary, and it never changes
// between releases: the release copies the committed one from packaging/launcher
// as is. As root it copies the app's `pulsed` into a root-only directory, checks
// THE COPY against the certificate it was built with, and runs it with `execv`.
// An updated `pulsed` therefore runs without a new approval, and nothing can swap
// it between the check and the launch.
//
// Run by anyone else than root, it does a dry run: same copy and check, in a
// temporary directory, without running anything (scripts/build-app.sh uses it).
//
// Everything here is frozen into the committed binary: keep it small.

#if canImport(PulseLauncherCore)
import PulseLauncherCore
import ProductIdentity
#endif
import Darwin
import Foundation
import os

let log = Logger(subsystem: ProductIdentity.logSubsystem, category: "launcher")
let arguments = CommandLine.arguments

if arguments.dropFirst().first == "--requirement" {
    print(LauncherPin.requirement)
    exit(0)
}

let isRoot = geteuid() == 0
// Contents/MacOS/pulse-launcher: Bundle.main is the app.
let bundle = Bundle.main.bundleURL
let plan = LaunchPlan(
    helper: bundle.appendingPathComponent(ProductIdentity.bundledDaemonRelativePath).path,
    stagingDirectory: isRoot ? ProductIdentity.launcherStagingDirectory
                             : (NSTemporaryDirectory() as NSString).appendingPathComponent("\(ProductIdentity.launcherName)-dry-run"),
    stagedName: ProductIdentity.daemonName,
    requirement: LauncherPin.requirement
)

let staged: String
do {
    staged = try Launcher.prepare(plan)
} catch {
    log.error("Refused to start \(plan.helper, privacy: .public): \(String(describing: error), privacy: .public)")
    guard isRoot else {
        FileHandle.standardError.write(Data("refused: \(error)\n".utf8))
        exit(1)
    }
    // A refused helper stays refused until the app changes: don't let launchd's
    // KeepAlive restart this every 2 seconds.
    sleep(10)
    exit(78)  // EX_CONFIG
}

guard isRoot else {
    print("dry run: \(plan.helper) satisfies \(plan.requirement)")
    unlink(staged)
    exit(0)
}

log.notice("Starting \(plan.helper, privacy: .public) from \(staged, privacy: .public)")
setenv(ProductIdentity.appBundleEnvironment, bundle.path, 1)
var argv: [UnsafeMutablePointer<CChar>?] = [strdup(staged)] + arguments.dropFirst().map { strdup($0) } + [nil]
execv(staged, &argv)
log.error("execv \(staged, privacy: .public): \(String(cString: strerror(errno)), privacy: .public)")
sleep(10)
exit(71)  // EX_OSERR
