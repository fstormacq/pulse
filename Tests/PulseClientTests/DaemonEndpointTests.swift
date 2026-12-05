import Foundation
import ProductIdentity
import PulseProtocol
import XCTest
@testable import PulseClient

/// Which install clients talk to, and how the two are told apart.
final class DaemonEndpointTests: XCTestCase {
    func testClientsPreferTheAppService() {
        XCTAssertEqual(DaemonEndpoint.preferredKind(isRegistered: { $0 == ProductIdentity.appServiceLabel }), .app)
        XCTAssertEqual(DaemonEndpoint.preferredKind(isRegistered: { $0 == ProductIdentity.machServiceName }), .classic)
        XCTAssertEqual(DaemonEndpoint.preferredKind(isRegistered: { _ in true }), .app, "both: the app's removes the classic one")
        XCTAssertEqual(DaemonEndpoint.preferredKind(isRegistered: { _ in false }), .classic, "neither: the classic name, for the messages")
    }

    func testAnUnknownMachServiceIsNotRegistered() {
        XCTAssertFalse(DaemonEndpoint.isRegistered("com.stormacq.pulse.test.\(UUID().uuidString)"))
    }

    func testInstallationsAreDetectedFromThePlistAndLaunchd() {
        let none = DaemonInstallations.detect(fileExists: { _ in false }, isRegistered: { _ in false })
        XCTAssertNil(none.active)
        XCTAssertEqual(none.summary, "not installed")

        let classic = DaemonInstallations.detect(fileExists: { $0 == ProductIdentity.launchDaemonPlistPath }, isRegistered: { _ in false })
        XCTAssertEqual(classic.active, .classic)
        XCTAssertTrue(classic.summary.contains("pulse service install"))

        let app = DaemonInstallations.detect(fileExists: { _ in false }, isRegistered: { $0 == ProductIdentity.appServiceLabel })
        XCTAssertEqual(app.active, .app)
        XCTAssertFalse(app.conflicting)
        XCTAssertTrue(app.summary.contains("Pulse.app"))

        let both = DaemonInstallations.detect(fileExists: { _ in true }, isRegistered: { _ in true })
        XCTAssertEqual(both.active, .app)
        XCTAssertTrue(both.conflicting)
    }

    func testLaunchctlPrintIsReadForTheFieldsThatExplainAFailure() {
        let output = """
        system/com.stormacq.pulse.service = {
        \tactive count = 0
        \tpath = /Applications/Pulse.app/Contents/Library/LaunchDaemons/com.stormacq.pulse.service.plist
        \tstate = spawn scheduled
        \tprogram identifier = pulse-launcher (mode: 2)
        \tlast exit code = 78: EX_CONFIG
        \tspawn type = daemon (3)
        \tendpoints = {
        \t\t"com.stormacq.pulse.service" = {
        \t\t\tstate = 0
        \t\t}
        \t}
        }
        """
        let info = LaunchdJobInfo.parse(output)
        XCTAssertEqual(info.state, "spawn scheduled")
        XCTAssertEqual(info.lastExitCode, "78: EX_CONFIG")
        XCTAssertNil(info.pid)
        XCTAssertTrue(info.needsApproval)

        let running = LaunchdJobInfo.parse("x = {\n\tstate = running\n\tpid = 7928\n\tlast exit code = (never exited)\n}")
        XCTAssertEqual(running, LaunchdJobInfo(state: "running", pid: 7928, lastExitCode: "(never exited)"))
        XCTAssertFalse(running.needsApproval)
    }

    func testNoDaemonPointsToTheRightFix() {
        XCTAssertTrue(DaemonClient.notRunningMessage(kind: .classic, executablePath: "/opt/homebrew/Cellar/pulse-cli/1.3.0/bin/pulse")
            .contains("sudo pulse service install"))
        let inApp = DaemonClient.notRunningMessage(kind: .classic, executablePath: "/Applications/Pulse.app/Contents/Helpers/pulse")
        XCTAssertTrue(inApp.contains("Open Pulse"))
        XCTAssertFalse(inApp.contains("sudo"))
        XCTAssertTrue(DaemonClient.notRunningMessage(kind: .app, executablePath: "/usr/local/bin/pulse").contains("Settings › Service"))
    }
}
