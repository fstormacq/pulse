import Foundation
import XCTest
@testable import SMCtlDaemonCore
import SMCCore
import ProductIdentity
import SMCtlProtocol

/// Pulse.app's service: its kind, the removal of the classic install, the
/// restart after an update, and the `pulse` link.
final class AppServiceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).resolvingSymlinksInPath().appendingPathComponent("app-service-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func daemon(_ service: DaemonServiceDTO) -> SmctlDaemon {
        let daemon = SmctlDaemon(backend: nil, reader: nil, capabilities: Capabilities(),
                                 configPath: root.appendingPathComponent("config.toml").path)
        daemon.service = service
        return daemon
    }

    // MARK: Kind

    func testTheKindComesFromTheAppPlistArgument() {
        XCTAssertEqual(DaemonServiceKind.fromArguments(["/Library/PrivilegedHelperTools/com.stormacq.pulse.service/pulsed", "--app-service"]), .app)
        XCTAssertEqual(DaemonServiceKind.fromArguments(["/Library/PrivilegedHelperTools/com.stormacq.pulse.daemon"]), .classic)
        XCTAssertEqual(DaemonServiceKind.fromArguments(["--app-service"]), .classic, "argv[0] is the program, not an option")
    }

    func testTheTwoInstallsNeverShareAMachService() {
        XCTAssertNotEqual(DaemonServiceKind.app.machServiceName, DaemonServiceKind.classic.machServiceName)
        XCTAssertEqual(DaemonServiceKind.classic.machServiceName, ProductIdentity.machServiceName, "classic installs keep their name")
        XCTAssertEqual(DaemonServiceKind.app.machServiceName, ProductIdentity.appServiceLabel)
    }

    func testPrepareReadsTheBundleTheLauncherReports() {
        let service = smctldPrepareService(arguments: ["pulsed", ProductIdentity.appServiceArgument],
                                           environment: [ProductIdentity.appBundleEnvironment: "/Applications/Pulse.app"])
        XCTAssertEqual(service, DaemonServiceDTO(kind: .app, appBundlePath: "/Applications/Pulse.app"))
        XCTAssertEqual(smctldPrepareService(arguments: ["pulsed"], environment: [:]), DaemonServiceDTO(kind: .classic))
    }

    func testTelemetryAndStatusReportTheInstall() {
        let service = DaemonServiceDTO(kind: .app, appBundlePath: "/Applications/Pulse.app")
        let daemon = daemon(service)
        XCTAssertEqual(daemon.telemetry(leaseOwner: nil).service, service)
        XCTAssertEqual(daemon.daemonStatus().service, service)
    }

    func testTelemetryFromAnOlderDaemonDecodesWithoutAService() throws {
        let daemon = daemon(DaemonServiceDTO(kind: .app))
        var json = try JSONSerialization.jsonObject(with: SMCtlProtocolCoding.encode(daemon.telemetry(leaseOwner: nil))) as! [String: Any]
        json.removeValue(forKey: "service")
        let decoded = try SMCtlProtocolCoding.decode(TelemetryDTO.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.service)
    }

    // MARK: Restart

    func testTheAppServiceRestartsAfterReplying() {
        let daemon = daemon(DaemonServiceDTO(kind: .app))
        let exited = expectation(description: "exit")
        daemon.terminate = { exited.fulfill() }
        XCTAssertNoThrow(try daemon.restartService())
        wait(for: [exited], timeout: 2)
    }

    func testAClassicServiceNeverRestartsOnRequest() {
        let daemon = daemon(DaemonServiceDTO(kind: .classic))
        let exited = expectation(description: "exit")
        exited.isInverted = true
        daemon.terminate = { exited.fulfill() }
        XCTAssertThrowsError(try daemon.restartService())
        wait(for: [exited], timeout: 0.6)
    }

    // MARK: Classic install removal

    func testTheClassicJobIsStoppedBeforeItsFilesAreRemoved() {
        var steps: [String] = []
        var files: Set<String> = [ProductIdentity.launchDaemonPlistPath, ProductIdentity.installedHelperPath, ProductIdentity.configPath]
        let migration = ClassicInstallMigration(
            fileExists: { files.contains($0) },
            removeItem: { steps.append("rm \($0)"); files.remove($0) },
            launchctl: { arguments in steps.append(arguments.joined(separator: " ")); return 0 }
        )
        let log = migration.run()
        XCTAssertEqual(steps, [
            "print system/\(ProductIdentity.machServiceName)",
            "bootout system/\(ProductIdentity.machServiceName)",
            "rm \(ProductIdentity.launchDaemonPlistPath)",
            "rm \(ProductIdentity.installedHelperPath)"
        ])
        XCTAssertEqual(files, [ProductIdentity.configPath], "the configuration is kept")
        XCTAssertEqual(log.count, 3)
    }

    func testNothingToRemoveDoesNothing() {
        var steps: [String] = []
        let migration = ClassicInstallMigration(
            fileExists: { _ in false },
            removeItem: { steps.append("rm \($0)") },
            launchctl: { arguments in steps.append(arguments.joined(separator: " ")); return 113 }
        )
        XCTAssertEqual(migration.run(), [])
        XCTAssertEqual(steps, ["print system/\(ProductIdentity.machServiceName)"])
    }

    func testALoadedJobWithoutFilesIsStillStopped() {
        var steps: [String] = []
        let migration = ClassicInstallMigration(
            fileExists: { _ in false },
            removeItem: { steps.append("rm \($0)") },
            launchctl: { arguments in steps.append(arguments.joined(separator: " ")); return 0 }
        )
        migration.run()
        XCTAssertEqual(steps.last, "bootout system/\(ProductIdentity.machServiceName)")
    }

    func testAFailedRemovalIsLoggedAndTheRestGoesOn() {
        var removed: [String] = []
        let migration = ClassicInstallMigration(
            fileExists: { _ in true },
            removeItem: { path in
                if path == ProductIdentity.launchDaemonPlistPath { throw CocoaError(.fileWriteNoPermission) }
                removed.append(path)
            },
            launchctl: { _ in 0 }
        )
        let log = migration.run()
        XCTAssertEqual(removed, [ProductIdentity.installedHelperPath])
        XCTAssertTrue(log.contains { $0.hasPrefix("Could not remove \(ProductIdentity.launchDaemonPlistPath)") })
    }

    // MARK: The pulse command

    private func makeApp() throws -> URL {
        let app = root.appendingPathComponent("Pulse.app")
        let helpers = app.appendingPathComponent("Contents/Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let cli = helpers.appendingPathComponent(ProductIdentity.cliName)
        try Data("#!/bin/sh\n".utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        return app
    }

    func testTheLinkPointsAtTheServicesOwnBundle() throws {
        let app = try makeApp()
        let link = root.appendingPathComponent("bin/pulse").path
        let result = try CommandLineToolLink(linkPath: link).install(appBundlePath: app.path)
        XCTAssertEqual(result.target, app.appendingPathComponent("Contents/Helpers/pulse").path)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link), result.target)
        // Again: the old link is replaced.
        XCTAssertNoThrow(try CommandLineToolLink(linkPath: link).install(appBundlePath: app.path))
    }

    func testAFileInPlaceOfTheLinkIsNeverReplaced() throws {
        let app = try makeApp()
        let link = root.appendingPathComponent("pulse")
        try Data("mine".utf8).write(to: link)
        XCTAssertThrowsError(try CommandLineToolLink(linkPath: link.path).install(appBundlePath: app.path))
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "mine")
    }

    func testOnlyTheAppServiceLinksTheCommand() throws {
        XCTAssertThrowsError(try daemon(DaemonServiceDTO(kind: .classic)).installCommandLineTool())
        XCTAssertThrowsError(try CommandLineToolLink(linkPath: root.appendingPathComponent("p").path).install(appBundlePath: nil))
        XCTAssertThrowsError(try CommandLineToolLink(linkPath: root.appendingPathComponent("p").path).install(appBundlePath: root.path),
                             "not an app bundle")
    }
}

/// "Uninstall Pulse completely", the root part, on a temporary tree.
final class PulseRemovalTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("removal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func path(_ name: String) -> String { root.appendingPathComponent(name).path }

    private func removal() throws -> PulseRemoval {
        try FileManager.default.createDirectory(atPath: path("etc-pulse"), withIntermediateDirectories: true)
        try Data("[fan]\n".utf8).write(to: URL(fileURLWithPath: path("etc-pulse/config.toml")))
        try FileManager.default.createDirectory(atPath: path("staging"), withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: path("plist")))
        try Data().write(to: URL(fileURLWithPath: path("helper")))
        return PulseRemoval(configDirectory: path("etc-pulse"), cliLinkPath: path("bin-pulse"),
                            stagingDirectory: path("staging"), classicFiles: [path("plist"), path("helper")])
    }

    func testTheAppServiceRemovesConfigLinkAndStagingButNoClassicFiles() throws {
        let removal = try removal()
        try FileManager.default.createSymbolicLink(atPath: path("bin-pulse"), withDestinationPath: "/Applications/Pulse.app/Contents/Helpers/pulse")
        let result = removal.run(kind: .app)
        XCTAssertEqual(Set(result.removed), [path("etc-pulse"), path("bin-pulse"), path("staging")])
        XCTAssertTrue(result.failed.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("plist")), "a classic install is not this service's to remove")
    }

    func testAClassicServiceAlsoRemovesItsJobFiles() throws {
        let result = try removal().run(kind: .classic)
        XCTAssertTrue(result.removed.contains(path("plist")))
        XCTAssertTrue(result.removed.contains(path("helper")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path("etc-pulse")))
    }

    func testALinkToAnythingButAnAppsCLIIsKept() throws {
        let removal = try removal()
        try FileManager.default.createSymbolicLink(atPath: path("bin-pulse"), withDestinationPath: "/opt/homebrew/Cellar/pulse-cli/1.2.0/bin/pulse")
        _ = removal.run(kind: .app)
        XCTAssertNotNil(try? FileManager.default.destinationOfSymbolicLink(atPath: path("bin-pulse")))
        // A real file in place of the link is never deleted either.
        try FileManager.default.removeItem(atPath: path("bin-pulse"))
        try Data("mine".utf8).write(to: URL(fileURLWithPath: path("bin-pulse")))
        _ = removal.run(kind: .app)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path("bin-pulse")))
    }

    func testMissingFilesAreNotFailuresAndFailuresAreReported() throws {
        var removal = try removal()
        removal.removeItem = { path in
            if path.hasSuffix("staging") { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(atPath: path)
        }
        let result = removal.run(kind: .app)
        XCTAssertEqual(result.failed.count, 1)
        XCTAssertTrue(result.failed[0].hasPrefix(path("staging")))
        XCTAssertFalse(result.removed.contains(path("bin-pulse")), "no link: nothing to report")
    }
}
