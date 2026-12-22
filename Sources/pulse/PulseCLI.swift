import ArgumentParser
import Darwin
import Foundation
import SMCCore
import PulseClient
import PulseProtocol
import ProductIdentity

func withDaemon<T>(_ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch let error as PulseClientError {
        throw CLIError(error.localizedDescription)
    }
}

/// A failure while running a valid command (no service, missing rights, a
/// refused change): printed as `Error: …` without the usage line, exit code 1.
/// `ValidationError` stays for mistakes in the command line itself (exit 64).
struct CLIError: Error, LocalizedError, CustomStringConvertible {
    var message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
    var errorDescription: String? { message }
}

final class LockedISO8601Formatter: @unchecked Sendable {
    private let formatter = ISO8601DateFormatter()
    private let lock = NSLock()

    func string(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

enum CLIFormatters {
    static let iso8601 = LockedISO8601Formatter()
}

// MARK: - Daemon install path resolution (#8)

/// Real path of the running executable, independent of how it was launched. Under a
/// PATH lookup argv[0] is just "pulse", so the old argv[0]-based resolution fell back
/// to the working directory and `service install` could not find pulsed (#8).
func currentExecutablePath() -> String? {
    var size: UInt32 = 0
    _ = _NSGetExecutablePath(nil, &size)  // first call reports the required buffer size
    guard size > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return nil }
    return String(cString: buffer)
}

/// pulsed sits next to pulse. Pure and testable. The path is deliberately left
/// un-resolved — the stable /opt/homebrew/bin symlink, not the versioned Cellar
/// target — so the LaunchDaemon keeps pointing at a valid binary across `brew upgrade`.
///
/// Pulse: when the CLI is run through a symlink whose directory has no daemon
/// (Settings › Service links /usr/local/bin/pulse into Pulse.app), fall back to
/// the daemon next to the link's target, inside the app bundle.
func daemonPath(
    besideExecutable executablePath: String,
    resolve: (String) -> String = { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
    fileExists: (String) -> Bool
) -> String? {
    for executable in [executablePath, resolve(executablePath)] {
        let directory = URL(fileURLWithPath: executable).deletingLastPathComponent()
        let candidate = directory.appendingPathComponent(ProductIdentity.daemonName).standardizedFileURL.path
        if fileExists(candidate) { return candidate }
    }
    return nil
}

@main
struct PulseCLI: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: ProductIdentity.cliName,
        abstract: "Watch your Mac's temperatures and control its fans and battery.",
        discussion: """
        Run \(ProductIdentity.cliName) on its own for a live overview (Ctrl-C to quit).

        Examples:
          \(ProductIdentity.cliName) status
          \(ProductIdentity.cliName) profile balanced
          \(ProductIdentity.cliName) fan set 40%
          \(ProductIdentity.cliName) battery limit 80
        """,
        version: PulseProtocolInfo.version,
        subcommands: [
            Status.self, ProfileCommand.self, CurveCommand.self, FanCommand.self, StressCommand.self,
            BatteryCommand.self, ConfigCommand.self, ServiceCommand.self, Doctor.self
        ],
        defaultSubcommand: Status.self
    )

    static func main() {
        if let message = RemovedCommand.message(for: Array(CommandLine.arguments.dropFirst())) {
            fputs("Error: \(message)\n", stderr)
            Darwin.exit(ExitCode.validationFailure.rawValue)
        }
        DaemonClient.outdatedDaemonHandler = DaemonAutoUpdate.update(installed:)
        main(defaultArguments(Array(CommandLine.arguments.dropFirst()), stdoutIsTerminal: isatty(STDOUT_FILENO) == 1))
    }

    /// Plain `pulse` in a terminal is the live view; piped, a single reading.
    static func defaultArguments(_ arguments: [String], stdoutIsTerminal: Bool) -> [String] {
        arguments.isEmpty && stdoutIsTerminal ? ["status", "--watch"] : arguments
    }
}

func parseOnOff(_ setting: String) throws -> Bool {
    switch setting.lowercased() {
    case "on": return true
    case "off": return false
    default: throw ValidationError("Use on or off (got '\(setting)').")
    }
}

func formatRPM(_ value: Double) -> String {
    "\(String(format: "%.0f", value)) RPM"
}

enum CLIJSON {
    static func encodeString<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

@discardableResult
func runProcess(_ executable: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments

    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    // Read before waiting: a child that fills the pipe buffer blocks until
    // someone reads it, and would never exit.
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let output = String(data: data, encoding: .utf8) ?? ""
    guard process.terminationStatus == 0 else {
        throw CLIError(output.isEmpty ? "\(executable) failed with status \(process.terminationStatus)" : output)
    }
    return output
}
