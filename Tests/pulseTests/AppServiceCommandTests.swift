import Foundation
import ProductIdentity
import PulseClient
import PulseProtocol
import XCTest
@testable import pulse

/// The CLI side of the two installs: the app's property list, `service install`
/// refusing to compete with the app's service, `daemon status` and `doctor`.
final class AppServiceCommandTests: XCTestCase {
    private func plist(_ text: String) throws -> [String: Any] {
        try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any])
    }

    func testTheAppPlistRunsTheLauncherOnItsOwnMachService() throws {
        let values = try plist(ServiceInstall.appServicePlist())
        XCTAssertEqual(values["Label"] as? String, ProductIdentity.appServiceLabel)
        XCTAssertEqual(values["BundleProgram"] as? String, "Contents/MacOS/\(ProductIdentity.launcherName)")
        XCTAssertEqual(values["ProgramArguments"] as? [String], [ProductIdentity.launcherName, ProductIdentity.appServiceArgument])
        XCTAssertEqual(values["MachServices"] as? [String: Bool], [ProductIdentity.appServiceLabel: true])
        XCTAssertEqual(values["AssociatedBundleIdentifiers"] as? [String], [ProductIdentity.appBundleIdentifier])
        XCTAssertEqual(values["KeepAlive"] as? Bool, true)
        XCTAssertEqual(values["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(values["ThrottleInterval"] as? Int, ServiceInstall.throttleInterval)
        XCTAssertNil(values["Program"], "BundleProgram only: SMAppService resolves it inside the app")
    }

    func testTheTwoPlistsNeverClaimTheSameName() throws {
        let classic = try plist(ServiceInstall.plist())
        let app = try plist(ServiceInstall.appServicePlist())
        XCTAssertNotEqual(classic["Label"] as? String, app["Label"] as? String)
        XCTAssertTrue(Set((classic["MachServices"] as? [String: Bool] ?? [:]).keys)
            .isDisjoint(with: (app["MachServices"] as? [String: Bool] ?? [:]).keys))
    }

    func testDaemonInstallRefusesWhileTheAppServiceIsLoaded() {
        XCTAssertNil(ServiceInstall.refusal(DaemonInstallations(classicInstalled: false, appServiceLoaded: false)))
        XCTAssertNil(ServiceInstall.refusal(DaemonInstallations(classicInstalled: true, appServiceLoaded: false)), "reinstalling the classic one is fine")
        let refusal = ServiceInstall.refusal(DaemonInstallations(classicInstalled: false, appServiceLoaded: true))
        XCTAssertNotNil(refusal)
        XCTAssertTrue(refusal?.contains("Settings › Service") == true)
    }

    func testDaemonStatusSaysWhoInstalledIt() {
        let none = DaemonInstallations(classicInstalled: false, appServiceLoaded: false)
        XCTAssertEqual(ServiceStatus.installedBy(nil, installs: none), "pulse service install", "a daemon before 1.3 is classic")
        XCTAssertEqual(ServiceStatus.installedBy(DaemonServiceDTO(kind: .app, appBundlePath: "/Applications/Pulse.app"), installs: none),
                       "Pulse.app (System Settings › Login Items), from /Applications/Pulse.app")
        let both = DaemonInstallations(classicInstalled: true, appServiceLoaded: true)
        XCTAssertTrue(ServiceStatus.installedBy(DaemonServiceDTO(kind: .app), installs: both).contains("removed when the service restarts"))
    }

    func testTheSigningScriptsUseTheSameNamesAsTheCode() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/signing/common.sh"), encoding: .utf8)
        func value(_ name: String) -> String? {
            script.split(separator: "\n").first { $0.hasPrefix("\(name)=") }
                .map { String($0.dropFirst(name.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }
        XCTAssertEqual(value("PULSE_DAEMON_SIGNING_ID"), ProductIdentity.daemonSigningIdentifier)
        XCTAssertEqual(value("PULSE_CLI_SIGNING_ID"), ProductIdentity.cliSigningIdentifier)
        XCTAssertEqual(value("PULSE_LAUNCHER_SIGNING_ID"), ProductIdentity.launcherSigningIdentifier)
        XCTAssertEqual(value("PULSE_LAUNCHER_NAME"), ProductIdentity.launcherName)
        XCTAssertEqual(value("PULSE_APP_SERVICE_PLIST"), ProductIdentity.appServicePlistName)
    }
}

final class DoctorServiceTests: XCTestCase {
    private func report(running: Bool, service: DaemonServiceKind? = nil, version: String = "1.3.0",
                        classic: Bool = false, appLoaded: Bool = false, lastExit: String? = nil) -> DoctorReport {
        DoctorReport(
            timestamp: Date(timeIntervalSince1970: 0),
            machine: .init(model: "Mac16,10", chip: "Apple M4", macOS: "27.2.1", memoryGB: 16),
            daemon: .init(running: running, version: running ? version : nil, cliVersion: "1.3.0",
                          profile: running ? "balanced" : nil, configPath: nil, lastError: nil,
                          message: running ? nil : "not answering",
                          service: running ? service : nil, appBundlePath: service == .app ? "/Applications/Pulse.app" : nil,
                          classicInstalled: classic, appServiceLoaded: appLoaded,
                          appServiceState: lastExit == nil ? nil : "spawn scheduled", appServiceLastExit: lastExit),
            smc: .init(readable: true, message: nil, fans: [], ftstAvailable: false, expectedUnlockPath: "none",
                       chargingControl: nil, adapterControl: nil, batteryReadable: false, temperatureGroups: [:]),
            safety: nil,
            conflicts: []
        )
    }

    private func check(_ name: String, _ report: DoctorReport) -> [DoctorCheck] {
        DoctorCheck.evaluate(report).filter { $0.name == name }
    }

    func testTheRunningInstallIsReported() {
        XCTAssertTrue(check("service", report(running: true, service: .app, appLoaded: true)).first?.detail.contains("Pulse.app") == true)
        XCTAssertEqual(check("service", report(running: true, service: .classic, classic: true)).first?.detail, "pulse service install")
    }

    func testAnOutOfDateAppServiceIsLeftToTheApp() {
        let versions = check("versions", report(running: true, service: .app, version: "1.2.9", appLoaded: true))
        XCTAssertTrue(versions.first?.detail.contains("open Pulse") == true)
        XCTAssertFalse(versions.first?.detail.contains("reinstall") == true)
    }

    func testAnApprovedServiceThatMacOSRefusesToRunAsksForApprovalAgain() {
        let daemon = check("daemon", report(running: false, appLoaded: true, lastExit: "78: EX_CONFIG"))
        XCTAssertEqual(daemon.first?.level, .problem)
        XCTAssertTrue(daemon.first?.detail.contains("approved again") == true)
    }

    func testBothInstallsAreAWarning() {
        let checks = check("service", report(running: true, service: .app, classic: true, appLoaded: true))
        XCTAssertTrue(checks.contains { $0.level == .warning })
    }
}
