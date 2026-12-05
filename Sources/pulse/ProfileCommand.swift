import ArgumentParser
import Foundation
import ProductIdentity
import PulseClient
import PulseProtocol

// `pulse profile [name]`: list the profiles, or switch to one.

struct ProfileCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "profile",
        abstract: "List the fan profiles, or switch to one.",
        discussion: """
        Profiles are the built-in presets, your own curves, and 'auto' (macOS runs the fans).
        Make your own with '\(ProductIdentity.cliName) curve set'.

        Examples:
          \(ProductIdentity.cliName) profile
          \(ProductIdentity.cliName) profile balanced
        """
    )

    @Argument(help: "Profile to switch to. Omit to list them.")
    var name: String?

    @Flag(name: .long, help: "Print machine-readable JSON (the list only).")
    var json = false

    func validate() throws {
        if name != nil, json { throw ValidationError("--json lists the profiles; drop the profile name or --json.") }
    }

    func run() throws {
        let client = DaemonClient()
        if let name {
            let list = try withDaemon { try client.listFanCurves() }
            let known = ["auto"] + list.curves.map(\.spec.name)
            guard known.contains(name.lowercased()) else {
                throw ValidationError("No profile named '\(name)'. Try one of: \(known.joined(separator: ", ")).")
            }
            try withDaemon { try client.setFanProfile(name.lowercased()) }
            print("Profile \(name.lowercased()) is active.")
            return
        }
        let list = try withDaemon { try client.listFanCurves() }
        if json {
            print(try CLIJSON.encodeString(list))
        } else {
            print(CurveList.render(list), terminator: "")
        }
    }
}
