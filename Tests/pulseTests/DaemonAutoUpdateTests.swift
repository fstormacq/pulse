import XCTest
@testable import pulse

final class DaemonAutoUpdateTests: XCTestCase {
    private func should(_ arguments: [String], stdin: Bool = true, stderr: Bool = true, env: [String: String] = [:]) -> Bool {
        DaemonAutoUpdate.shouldUpdate(arguments: arguments, stdinIsTerminal: stdin, stderrIsTerminal: stderr, environment: env)
    }

    func testUpdatesFromAnInteractiveCommand() {
        XCTAssertTrue(should(["status"]))
        XCTAssertTrue(should(["profile", "balanced"]))
    }

    func testNeverWithoutATerminal() {
        XCTAssertFalse(should(["status"], stdin: false), "sudo could not ask for the password")
        XCTAssertFalse(should(["status"], stderr: false))
    }

    func testNeverForScriptsOrDaemonCommands() {
        XCTAssertFalse(should(["status", "--json"]))
        XCTAssertFalse(should(["service", "uninstall"]))
        XCTAssertFalse(should(["service", "status"]))
        XCTAssertFalse(should(["status"], env: ["PULSE_NO_DAEMON_UPDATE": "1"]))
    }
}
