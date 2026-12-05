import ArgumentParser
import Foundation
import ProductIdentity
import PulseClient
import PulseProtocol

// `pulse config [key] [value]`: the few settings the service keeps.

enum ConfigKey: String, CaseIterable {
    case interval
    case batteryInterval = "battery-interval"
    case followApp = "follow-app"

    static var names: String { allCases.map(\.rawValue).joined(separator: ", ") }
}

/// A setting and the value it is asked to take. Pure, for tests.
enum ConfigChange: Equatable {
    case interval(Int)
    /// nil: read as often as on the adapter.
    case batteryInterval(Int?)
    case followApp(Bool)

    static func parse(key: String, value: String) throws -> ConfigChange {
        guard let known = ConfigKey(rawValue: key.lowercased()) else {
            throw ValidationError("Unknown setting '\(key)'. Settings: \(ConfigKey.names).")
        }
        switch known {
        case .interval:
            guard let seconds = Int(value), (1...5).contains(seconds) else {
                throw ValidationError("interval is a number of seconds from 1 to 5 (got '\(value)').")
            }
            return .interval(seconds)
        case .batteryInterval:
            if ["off", "same"].contains(value.lowercased()) { return .batteryInterval(nil) }
            guard let seconds = Int(value), (1...5).contains(seconds) else {
                throw ValidationError("battery-interval is 1 to 5 seconds, or off to use the same pace as on the adapter (got '\(value)').")
            }
            return .batteryInterval(seconds)
        case .followApp:
            switch value.lowercased() {
            case "on": return .followApp(true)
            case "off": return .followApp(false)
            default: throw ValidationError("follow-app is on or off (got '\(value)').")
            }
        }
    }
}

struct ConfigReport: Codable, Equatable {
    var interval: Int?
    var batteryInterval: Int?
    var followApp: Bool?

    init(interval: Int?, batteryInterval: Int?, followApp: Bool?) {
        self.interval = interval
        self.batteryInterval = batteryInterval
        self.followApp = followApp
    }

    init(telemetry: TelemetryDTO) {
        interval = telemetry.samplingInterval
        batteryInterval = telemetry.batterySamplingInterval
        followApp = telemetry.fanLease?.followsApp
    }

    func lines() -> [String] {
        [line(.interval), line(.batteryInterval), line(.followApp)]
    }

    func line(_ key: ConfigKey) -> String {
        let value: String
        switch key {
        case .interval: value = interval.map { "\($0) s" } ?? "unavailable (this service predates it)"
        case .batteryInterval: value = batteryInterval.map { "\($0) s" } ?? (interval == nil ? "unavailable (this service predates it)" : "off (same as interval)")
        case .followApp: value = followApp.map { $0 ? "on" : "off" } ?? "unavailable (this service predates it)"
        }
        return key.rawValue.padding(toLength: 18, withPad: " ", startingAt: 0) + value
    }
}

struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Show or change the service's settings.",
        discussion: """
        interval          seconds between sensor reads, 1 to 5 (shorter reacts faster, longer saves energy)
        battery-interval  the same while on battery, 1 to 5, or off to use the interval above
        follow-app        on: curves run only while Pulse.app is open; off: they keep running without it

        Examples:
          \(ProductIdentity.cliName) config
          \(ProductIdentity.cliName) config interval 3
          \(ProductIdentity.cliName) config follow-app off
        """
    )

    @Argument(help: "Setting: \(ConfigKey.names). Omit to show them all.")
    var key: String?

    @Argument(help: "New value. Omit to show the current one.")
    var value: String?

    @Flag(name: .long, help: "Print machine-readable JSON (when showing).")
    var json = false

    func validate() throws {
        if value != nil, key == nil { throw ValidationError("Give the setting name before its value.") }
        if let key {
            guard ConfigKey(rawValue: key.lowercased()) != nil else {
                throw ValidationError("Unknown setting '\(key)'. Settings: \(ConfigKey.names).")
            }
        }
        if let key, let value { _ = try ConfigChange.parse(key: key, value: value) }
        if json, value != nil { throw ValidationError("--json shows settings; drop it to change one.") }
    }

    func run() throws {
        let client = DaemonClient()
        if let key, let value {
            try apply(try ConfigChange.parse(key: key, value: value), client: client)
            return
        }
        let report = ConfigReport(telemetry: try withDaemon { try client.getTelemetry() })
        if json {
            print(try CLIJSON.encodeString(report))
        } else if let key, let known = ConfigKey(rawValue: key.lowercased()) {
            print(report.line(known))
        } else {
            print(report.lines().joined(separator: "\n"))
        }
    }

    private func apply(_ change: ConfigChange, client: DaemonClient) throws {
        switch change {
        case .interval(let seconds):
            try withDaemon { try client.setSamplingInterval(seconds: seconds, onBattery: false) }
            print("Sensors are read every \(seconds) s.")
        case .batteryInterval(let seconds):
            try withDaemon { try client.setSamplingInterval(seconds: seconds, onBattery: true) }
            print(seconds.map { "On battery, sensors are read every \($0) s." } ?? "On battery, sensors are read at the same pace as on the adapter.")
        case .followApp(let follow):
            let telemetry = try withDaemon { try client.getTelemetry() }
            guard let lease = telemetry.fanLease else {
                throw ValidationError("This \(ProductIdentity.daemonName) predates this setting: curves always keep running. Update it with 'sudo \(ProductIdentity.cliName) service install'.")
            }
            try withDaemon { try client.setFanLease(follow ? .followApp : .keepRunning) }
            print(Self.describeFollowApp((try? client.getTelemetry())?.fanLease ?? lease))
            if lease.holders > 0, !follow {
                print("Pulse is open: it turns this back on within seconds unless its setting Keep curves running when Pulse is closed is on.")
            }
        }
    }

    static func describeFollowApp(_ lease: FanLeaseDTO) -> String {
        var text = lease.followsApp
            ? "Curves run only while Pulse is open: macOS takes the fans back when it quits."
            : "Curves keep running when Pulse is closed."
        if let paused = lease.pausedProfile {
            text += "\nPulse is closed: profile \(paused) is paused and macOS runs the fans."
        }
        return text
    }
}
