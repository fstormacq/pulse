import ProductIdentity

/// Pulse 1.x command names that 2.0 removed. They are not aliases: they stop
/// with a message naming the new command, instead of ArgumentParser reading
/// the old name as an argument of the default `status` command.
enum RemovedCommand {
    /// The message for `arguments` (the command line without the program
    /// name), or nil when it does not start with a removed name.
    static func message(for arguments: [String]) -> String? {
        let words = arguments.prefix { !$0.hasPrefix("-") }
        guard let first = words.first else { return nil }
        let second = words.dropFirst().first
        let cli = ProductIdentity.cliName
        let old = ([first] + (second.map { [$0] } ?? [])).joined(separator: " ")

        func replaced(by new: String, _ old: String = old) -> String {
            "'\(cli) \(old)' was removed in Pulse 2.0. Use '\(cli) \(new)'."
        }

        switch (first, second) {
        case ("fan", "status"?): return replaced(by: "status")
        case ("fan", "profile"?): return replaced(by: "profile")
        case ("fan", "curve"?): return replaced(by: "curve")
        case ("fan", "stress"?): return replaced(by: "stress")
        case ("fan", "interval"?): return replaced(by: "config interval")
        case ("fan", "follow-app"?): return replaced(by: "config follow-app")
        case ("battery", "status"?): return replaced(by: "battery")
        case ("battery", "maintain"?): return replaced(by: "battery limit")
        case ("daemon", "ping"?): return replaced(by: "service status")
        case ("daemon", let sub?) where ["install", "uninstall", "restart", "status", "logs"].contains(sub):
            return replaced(by: "service \(sub)")
        case ("daemon", _): return replaced(by: "service", "daemon")
        case ("sensors", _): return replaced(by: "status", "sensors") + " Every SMC key: '\(cli) doctor --keys'."
        case ("power", _): return replaced(by: "status", "power")
        case ("debug", _): return replaced(by: "doctor --keys", "debug") + " It reads only: writing SMC keys is no longer possible."
        case ("display", _), ("alert", _): return "'\(cli) \(first)' was removed in Pulse 2.0, with no replacement."
        default: return nil
        }
    }
}
