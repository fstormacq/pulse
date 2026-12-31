import ArgumentParser
@testable import pulse
import PolicyEngine
import PulseProtocol
import XCTest

/// The MacBook test report of PR #31: removed 1.x names, runtime errors,
/// `curve list`, and macOS's own charge limit.
final class ReportFixesTests: XCTestCase {
    // MARK: removed 1.x commands

    func testRemovedCommandsNameTheirReplacement() {
        let cases: [([String], String)] = [
            (["sensors"], "Use 'pulse status'"),
            (["fan", "status"], "Use 'pulse status'"),
            (["fan", "profile", "balanced"], "Use 'pulse profile'"),
            (["fan", "curve", "list"], "Use 'pulse curve'"),
            (["fan", "stress"], "Use 'pulse stress'"),
            (["fan", "interval", "2"], "Use 'pulse config interval'"),
            (["fan", "follow-app", "on"], "Use 'pulse config follow-app'"),
            (["battery", "status", "--json"], "Use 'pulse battery'"),
            (["battery", "maintain", "80"], "Use 'pulse battery limit'"),
            (["daemon", "install"], "Use 'pulse service install'"),
            (["daemon", "ping"], "Use 'pulse service status'"),
            (["daemon"], "Use 'pulse service'"),
            (["power", "status"], "Use 'pulse status'"),
            (["debug", "write", "F0Md", "01"], "writing SMC keys is no longer possible"),
            (["display", "list"], "with no replacement"),
            (["alert", "status"], "with no replacement")
        ]
        for (arguments, expected) in cases {
            let message = RemovedCommand.message(for: arguments)
            XCTAssertTrue(message?.contains("removed in Pulse 2.0") == true, "\(arguments)")
            XCTAssertTrue(message?.contains(expected) == true, "\(arguments): \(message ?? "nil")")
        }
    }

    func testCurrentCommandsAreNotIntercepted() {
        for arguments in [[], ["status"], ["--watch"], ["fan", "set", "40%"], ["fan", "auto"], ["battery"],
                          ["battery", "limit", "80"], ["service", "status"], ["profile", "balanced"], ["--help"]] {
            XCTAssertNil(RemovedCommand.message(for: arguments), "\(arguments)")
        }
    }

    // MARK: runtime errors

    func testRuntimeErrorsPrintTheirMessageOnly() {
        let error = CLIError("No curve named 'x'.")
        XCTAssertEqual(PulseCLI.message(for: error), "No curve named 'x'.")
        XCTAssertEqual(PulseCLI.exitCode(for: error), .failure)
        XCTAssertEqual(PulseCLI.exitCode(for: ValidationError("bad")), .validationFailure)
    }

    // MARK: curve list

    func testCurveListShowsOnlyYourCurves() throws {
        let mine = FanCurveSpec(name: "night", label: "Night", sensors: ["Tp*"],
                                shape: try FanCurveShape(kind: .linear, startCelsius: 60, endCelsius: 90))
        let list = FanCurveListDTO(
            activeProfile: "balanced",
            curves: FanCurvePresets.all.map { FanCurveEntryDTO(builtin: true, spec: $0) } + [FanCurveEntryDTO(builtin: false, spec: mine)],
            invalid: [:]
        )
        let custom = CurveList.customOnly(list)
        XCTAssertEqual(custom.curves.map(\.spec.name), ["night"])
        var changed = list
        changed.curves[1].modified = true
        XCTAssertEqual(CurveList.customOnly(changed).curves.map(\.spec.name), ["balanced", "night"], "and the presets you changed")
        XCTAssertTrue(CurveList.render(changed).contains("modified"))
        XCTAssertFalse(CurveList.renderCustom(custom).contains("auto"))
        XCTAssertTrue(CurveList.renderCustom(CurveList.customOnly(FanCurveListDTO(
            activeProfile: "auto", curves: FanCurvePresets.all.map { FanCurveEntryDTO(builtin: true, spec: $0) }, invalid: [:]
        ))).hasPrefix("No curves of your own yet."))
    }

    // MARK: macOS's own charge limit

    private func battery(control: Bool, systemLimit: Int?, charge: Int? = 80) -> BatteryStatusDTO {
        BatteryStatusDTO(
            timestamp: Date(), chargePercent: charge, isCharging: false, pluggedIn: true,
            chargingControlSupported: control, adapterControlSupported: true, chargingControlGroup: control ? "x" : nil,
            adapterControlGroup: "tahoe-adapter", configuredLimit: "100", lowerBound: 100, upperBound: 100,
            sleepPolicy: "strict", message: nil, systemChargeLimit: systemLimit
        )
    }

    func testLimitIsRefusedWithoutChargingControl() {
        let message = BatteryLimitValue.unsupportedMessage(battery(control: false, systemLimit: 80))
        XCTAssertEqual(message, "This Mac gives Pulse no control over charging. Set a limit in System Settings › Battery › Charging. macOS limits charging to 80% now.")
        XCTAssertNil(BatteryLimitValue.unsupportedMessage(battery(control: true, systemLimit: nil)))
        XCTAssertEqual(BatteryLimitValue.unsupportedMessage(battery(control: false, systemLimit: nil, charge: nil)), "This Mac has no battery.")
    }

    func testStatusShowsTheMacOSLimit() {
        var report = StatusReport(
            timestamp: Date(), daemon: .init(running: true, version: "2.0.0", message: nil), profile: "auto",
            temperatures: [], fans: [], curve: [], power: [], safety: nil, conflicts: [], memory: nil
        )
        report.battery = battery(control: false, systemLimit: 80)
        XCTAssertTrue(report.humanDescription.contains("80%  plugged in, not charging · limit 80% (macOS)"), report.humanDescription)
    }

    func testOlderDaemonsSendNoMacOSLimit() throws {
        let json = #"{"timestamp":0,"chargingControlSupported":false,"adapterControlSupported":false,"configuredLimit":"100","lowerBound":100,"upperBound":100,"sleepPolicy":"strict"}"#
        let status = try JSONDecoder().decode(BatteryStatusDTO.self, from: Data(json.utf8))
        XCTAssertNil(status.systemChargeLimit)
    }
}
