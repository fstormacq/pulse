import ArgumentParser
import Foundation
import PolicyEngine
import ProductIdentity
import PulseClient
import PulseProtocol

// `pulse fan set` and `pulse fan auto`: manual fan speeds. Reading the fans is `pulse status`.

struct FanCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "fan",
        abstract: "Set the fans by hand, or give them back to macOS.",
        discussion: """
        Examples:
          \(ProductIdentity.cliName) fan set 40%
          \(ProductIdentity.cliName) fan set 2500 --fan 0
          \(ProductIdentity.cliName) fan auto
        """,
        subcommands: [FanSet.self, FanAuto.self]
    )
}

struct FanSet: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Hold the fans at a speed: RPM (2000) or percent (40%).",
        discussion: """
        A percent maps onto each fan's own range: 0% is its minimum RPM, 100% its maximum.

        Examples:
          \(ProductIdentity.cliName) fan set 40%
          \(ProductIdentity.cliName) fan set 2500 --fan 0
        """
    )

    @Argument(help: "Speed in RPM (2000) or percent of the fan's range (40%).")
    var value: String

    @Option(name: .long, help: "Fan number, starting at 0. Default: all fans.")
    var fan: Int?

    @Flag(name: .long, help: "Allow a speed below the fan's minimum (needs allow_below_minimum = true under [safety] in the config; the maximum always holds).")
    var force = false

    func validate() throws {
        _ = try FanTarget.parse(value)
    }

    func run() throws {
        let speed = try FanTarget.parse(value)
        let client = DaemonClient()
        let status: FansStatusDTO = try withDaemon { try client.getFans() }
        guard !status.fans.isEmpty else {
            throw ValidationError("\(ProductIdentity.daemonName) reports no fan on this Mac.")
        }
        let targets = try FanTarget.targets(speed, fans: status.fans, index: fan)
        for target in targets {
            try withDaemon { try client.setFanManual(index: target.index, rpm: target.rpm, force: force) }
        }
        let summary = targets.map { "fan \($0.index) \(formatRPM($0.rpm))" }.joined(separator: ", ")
        print("Set \(summary). Run '\(ProductIdentity.cliName) fan auto' to give the fans back to macOS.")
    }
}

/// What `fan set` was asked for, and the RPM it means for each fan. Pure, for tests.
enum FanTarget {
    /// `2000` or `40%`.
    static func parse(_ text: String) throws -> FanSpeedValue {
        let invalid = ValidationError("'\(text)' is not a fan speed. Use RPM like 2000, or a percent like 40%.")
        guard let value = try? FanSpeedValue(parsing: text) else { throw invalid }
        switch value {
        case .maximum:
            throw invalid
        case .rpm(let rpm):
            guard rpm.isFinite, rpm >= 0 else { throw invalid }
        case .percent(let percent):
            guard percent.isFinite, (0...100).contains(percent) else {
                throw ValidationError("A percent goes from 0% to 100% (got '\(text)').")
            }
        }
        return value
    }

    static func targets(_ speed: FanSpeedValue, fans: [FanStatusDTO], index: Int?) throws -> [(index: Int, rpm: Double)] {
        let chosen: [FanStatusDTO]
        if let index {
            guard let fan = fans.first(where: { $0.index == index }) else {
                let known = fans.map { String($0.index) }.joined(separator: ", ")
                throw ValidationError("There is no fan \(index). This Mac has fan\(fans.count == 1 ? "" : "s") \(known).")
            }
            chosen = [fan]
        } else {
            chosen = fans
        }
        return try chosen.map { fan in
            guard case .percent = speed else { return (fan.index, speed.rpm(in: FanSpeedRange(minimumRPM: 0, maximumRPM: 0))) }
            guard let minimum = fan.minimumRPM, let maximum = fan.maximumRPM, maximum > minimum else {
                throw ValidationError("Fan \(fan.index) does not report its range, so a percent means nothing. Give an RPM instead.")
            }
            return (fan.index, speed.rpm(in: FanSpeedRange(minimumRPM: minimum, maximumRPM: maximum)))
        }
    }
}

struct FanAuto: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auto",
        abstract: "Give the fans back to macOS.",
        discussion: "Example: \(ProductIdentity.cliName) fan auto --fan 1"
    )

    @Option(name: .long, help: "Fan number, starting at 0. Default: all fans.")
    var fan: Int?

    func run() throws {
        try withDaemon { try DaemonClient().setFanAuto(index: fan) }
        print(fan.map { "Fan \($0) is back under macOS control." } ?? "All fans are back under macOS control.")
    }
}
