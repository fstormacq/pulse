import ArgumentParser
import Darwin
import Foundation
import ProductIdentity
import PulseClient
import PulseProtocol

// `pulse battery …`: charge level and limit, one-shot charge and discharge, manual switches.

struct BatteryCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "battery",
        abstract: "Battery level and times, and the charge limit.",
        discussion: """
        Examples:
          \(ProductIdentity.cliName) battery
          \(ProductIdentity.cliName) battery limit 80
          \(ProductIdentity.cliName) battery limit off
        """,
        subcommands: [
            BatteryShow.self, BatteryLimit.self, BatteryCharge.self, BatteryDischarge.self,
            BatteryAdapter.self, BatteryCharging.self
        ],
        defaultSubcommand: BatteryShow.self
    )
}

struct BatteryShow: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Charge level, charging state, time estimates and the limit.",
        shouldDisplay: false
    )

    @Flag(name: .long, help: "Print machine-readable JSON.")
    var json = false

    func run() throws {
        let status: BatteryStatusDTO = try withDaemon { try DaemonClient().getBatteryStatus() }
        if json {
            print(try CLIJSON.encodeString(status))
            return
        }
        printBatteryStatus(status)
    }
}

/// `80`, `70-80` or `off`, as the daemon wants it ("100" means no limit). Pure, for tests.
enum BatteryLimitValue {
    static func parse(_ text: String) throws -> (limit: String, isOff: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        if trimmed == "off" || trimmed == "100" { return ("100", true) }
        let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        let numbers = parts.compactMap { Int($0) }
        guard (1...2).contains(parts.count), numbers.count == parts.count,
              numbers.allSatisfy({ (1...99).contains($0) }), numbers == numbers.sorted() else {
            throw ValidationError("'\(text)' is not a charge limit. Use a percent like 80, a range like 70-80, or off.")
        }
        return (trimmed, false)
    }
}

struct BatteryLimit: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "limit",
        abstract: "Keep the charge at or below a level: 80, a range like 70-80, or off.",
        discussion: """
        Examples:
          \(ProductIdentity.cliName) battery limit 80
          \(ProductIdentity.cliName) battery limit 70-80
          \(ProductIdentity.cliName) battery limit off
        """
    )

    @Argument(help: "80, 70-80 (charge below 70, stop at 80) or off.")
    var limit: String

    @Flag(name: .long, help: "Also cut adapter power to discharge down to the limit while above it (unreliable in clamshell mode).")
    var forceDischarge = false

    func validate() throws {
        let parsed = try BatteryLimitValue.parse(limit)
        if parsed.isOff, forceDischarge { throw ValidationError("--force-discharge needs a limit to discharge down to.") }
    }

    func run() throws {
        let client = DaemonClient()
        let parsed = try BatteryLimitValue.parse(limit)
        if !parsed.isOff { try requireChargingControl(client) }
        try withDaemon { try client.setChargeLimit(parsed.limit, forceDischarge: forceDischarge) }
        if parsed.isOff {
            _ = try? client.setChargingEnabled(true)
            _ = try? client.setAdapterEnabled(true)
            print("No charge limit. Charging and adapter power were restored when supported.")
        } else if forceDischarge {
            print("Charge limit \(parsed.limit), with force-discharge: adapter power is cut while above the limit.")
        } else {
            print("Charge limit \(parsed.limit).")
        }
    }
}

struct BatteryCharge: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "charge",
        abstract: "Charge once up to a percent.",
        discussion: "Example: \(ProductIdentity.cliName) battery charge 100"
    )

    @Argument(help: "Percent to charge up to.")
    var target: Int

    func validate() throws {
        guard (0...100).contains(target) else { throw ValidationError("The charge target is a percent from 0 to 100.") }
    }

    func run() throws {
        let client = DaemonClient()
        try requireChargingControl(client)
        try withDaemon { try client.setChargeLimit(String(target)) }
        _ = try? client.setAdapterEnabled(true)
        try withDaemon { try client.setChargingEnabled(true) }
        print("Charging up to \(target)%.")
    }
}

struct BatteryDischarge: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "discharge",
        abstract: "Run on battery down to a percent (stays in the foreground, Ctrl-C stops).",
        discussion: "Example: \(ProductIdentity.cliName) battery discharge 60"
    )

    @Argument(help: "Percent to discharge down to.")
    var target: Int

    func validate() throws {
        guard (0...100).contains(target) else { throw ValidationError("The discharge target is a percent from 0 to 100.") }
    }

    func run() throws {
        let client = DaemonClient()
        let initial: BatteryStatusDTO = try withDaemon { try client.getBatteryStatus() }
        guard initial.adapterControlSupported else {
            print("This Mac cannot cut adapter power, so it cannot discharge on purpose.")
            return
        }
        guard initial.foregroundDischargeSupported == true else {
            throw CLIError("This \(ProductIdentity.daemonName) cannot supervise a discharge safely. Update it with 'sudo \(ProductIdentity.cliName) service install'.")
        }
        guard let charge = initial.chargePercent else {
            print("No readable battery was found; discharge is not possible on this Mac.")
            return
        }
        guard charge > target else {
            print("The battery is at \(charge)%, not above \(target)%.")
            return
        }

        try withDaemon { try client.setAdapterEnabled(false, dischargeTarget: target) }
        print("Discharging to \(target)%. Press Ctrl-C to restore adapter power.")

        while true {
            sleep(10)
            let status: BatteryStatusDTO = try withDaemon { try client.getBatteryStatus() }
            guard let current = status.chargePercent else {
                print("The battery became unreadable; restoring adapter power.")
                return
            }
            print("Battery \(current)%")
            if current <= target {
                print("Target reached; restoring adapter power.")
                return
            }
            // Re-assert the cut every poll: SMC firmware can silently re-enable
            // adapter power (observed on M2 when the charging-enable key is
            // written while a cut is active), which would stall the discharge.
            try withDaemon { try client.setAdapterEnabled(false, dischargeTarget: target) }
        }
    }
}

struct BatteryCharging: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "charging",
        abstract: "Allow or block charging by hand: on or off.",
        discussion: "Example: \(ProductIdentity.cliName) battery charging off"
    )

    @Argument(help: "on or off.")
    var setting: String

    func validate() throws { _ = try parseOnOff(setting) }

    func run() throws {
        let enabled = try parseOnOff(setting)
        let client = DaemonClient()
        try withDaemon { try client.setChargingEnabled(enabled) }
        print("Charging \(enabled ? "allowed" : "blocked").")
        // A limit re-evaluates every few seconds and overwrites a manual toggle
        // that disagrees with it: say so instead of silently losing the change.
        if let status: BatteryStatusDTO = try? client.getBatteryStatus(), status.upperBound < 100 {
            print("Note: the limit \(status.configuredLimit) is active and may override this. Run '\(ProductIdentity.cliName) battery limit off' first for manual control.")
        }
    }
}

struct BatteryAdapter: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "adapter",
        abstract: "Cut or restore adapter power by hand: on or off.",
        discussion: "Example: \(ProductIdentity.cliName) battery adapter off"
    )

    @Argument(help: "on or off.")
    var setting: String

    func validate() throws { _ = try parseOnOff(setting) }

    func run() throws {
        let enabled = try parseOnOff(setting)
        try withDaemon { try DaemonClient().setAdapterEnabled(enabled) }
        if enabled {
            print("Adapter power is on.")
        } else {
            print("Adapter power is cut: the Mac runs on battery even while plugged in. Restore it with '\(ProductIdentity.cliName) battery adapter on'.")
        }
    }
}

/// Stops before saving a limit the service cannot enforce (macOS 27 Macs
/// without charging keys), and points at macOS's own setting instead.
func requireChargingControl(_ client: DaemonClient) throws {
    let status: BatteryStatusDTO = try withDaemon { try client.getBatteryStatus() }
    if let message = BatteryLimitValue.unsupportedMessage(status) { throw CLIError(message) }
}

extension BatteryLimitValue {
    /// Nil when the service can limit charging on this Mac. Pure, for tests.
    static func unsupportedMessage(_ status: BatteryStatusDTO) -> String? {
        guard !status.chargingControlSupported else { return nil }
        guard status.chargePercent != nil else { return "This Mac has no battery." }
        let current = status.systemChargeLimit.map { " macOS limits charging to \($0)% now." } ?? ""
        return "This Mac gives Pulse no control over charging. Set a limit in System Settings › Battery › Charging.\(current)"
    }
}

func printBatteryStatus(_ status: BatteryStatusDTO) {
    // A desktop Mac: nothing to read and nothing to control.
    if status.chargePercent == nil, status.chargingControlGroup == nil, status.adapterControlGroup == nil {
        print("This Mac has no battery.")
        return
    }
    print("Battery")
    print("  charge: \(status.chargePercent.map { "\($0)%" } ?? "unreadable")")
    print("  charging: \(status.isCharging.map { $0 ? "yes" : "no" } ?? "unknown")")
    print("  plugged in: \(status.pluggedIn.map { $0 ? "yes" : "no" } ?? "unknown")")
    if let minutes = status.timeToFullMinutes {
        print("  time to full: \(hoursMinutes(minutes))")
    } else if let minutes = status.timeToEmptyMinutes {
        print("  time remaining: \(hoursMinutes(minutes))")
    }
    let forceSuffix = status.forceDischarge == true ? ", force-discharge" : ""
    let limit = status.upperBound < 100
        ? "\(status.configuredLimit) (lower \(status.lowerBound)%, upper \(status.upperBound)%\(forceSuffix))"
        : "none"
    print("  limit: \(limit)")
    if let system = status.systemChargeLimit {
        print("  macOS limit: \(system)% (System Settings › Battery › Charging)")
    }
    print("  sleep policy: \(status.sleepPolicy)")
    print("  charging control: \(status.chargingControlGroup ?? "unsupported")")
    print("  adapter control: \(status.adapterControlGroup ?? "unsupported")")
    if let message = status.message {
        print("  note: \(message)")
    }
}
