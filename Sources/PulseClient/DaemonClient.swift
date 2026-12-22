import Foundation
import PulseProtocol
import ProductIdentity

public final class DaemonClient {
    private var connection: NSXPCConnection
    /// The install this client talks to, chosen when it connects: Pulse.app's
    /// service when launchd has it loaded, otherwise the classic one.
    public let serviceKind: DaemonServiceKind

    /// Called when the running daemon is an older release than this client.
    /// Returns true after replacing it (the CLI runs `sudo pulse service install`);
    /// false leaves the usual warning. Set once at startup, before any call.
    /// Never called for Pulse.app's service: the app updates it itself.
    nonisolated(unsafe) public static var outdatedDaemonHandler: ((_ installed: String) -> Bool)?

    public init() {
        serviceKind = DaemonEndpoint.preferredKind()
        connection = Self.makeConnection(serviceKind)
    }

    private static func makeConnection(_ kind: DaemonServiceKind) -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: kind.machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: PulseDaemonXPCProtocol.self)
        // Resumed exactly once here; a second resume would trap (over-resume).
        connection.resume()
        return connection
    }

    deinit {
        connection.invalidate()
    }

    public func ping() throws -> PingDTO {
        try call { proxy, reply in
            proxy.daemonPing(withReply: reply)
        }
    }

    public func getBatteryStatus() throws -> BatteryStatusDTO {
        try call { proxy, reply in
            proxy.getBatteryStatus(withReply: reply)
        }
    }

    public func getFans() throws -> FansStatusDTO {
        try call { proxy, reply in
            proxy.getFans(withReply: reply)
        }
    }

    public func getCapabilities() throws -> CapabilitiesDTO {
        try call { proxy, reply in
            proxy.getCapabilities(withReply: reply)
        }
    }

    public func getDaemonStatus() throws -> DaemonStatusDTO {
        try call { proxy, reply in
            proxy.getDaemonStatus(withReply: reply)
        }
    }

    public func setChargeLimit(_ limit: String, forceDischarge: Bool = false) throws {
        let data = try PulseXPCCoding.encode(SetChargeLimitRequestDTO(limit: limit, forceDischarge: forceDischarge))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setChargeLimit(data, withReply: reply)
        }
    }

    public func setChargingEnabled(_ enabled: Bool) throws {
        let data = try PulseXPCCoding.encode(SetEnabledRequestDTO(enabled: enabled))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setChargingEnabled(data, withReply: reply)
        }
    }

    public func setAdapterEnabled(_ enabled: Bool, dischargeTarget: Int? = nil) throws {
        let data = try PulseXPCCoding.encode(SetEnabledRequestDTO(enabled: enabled, dischargeTarget: dischargeTarget))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setAdapterEnabled(data, withReply: reply)
        }
    }

    /// `temporary`: a fan test (see `SetFanManualRequestDTO`).
    public func setFanManual(index: Int, rpm: Double, force: Bool, temporary: Bool = false) throws {
        let data = try PulseXPCCoding.encode(SetFanManualRequestDTO(index: index, rpm: rpm, force: force, temporary: temporary ? true : nil))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setFanManual(data, withReply: reply)
        }
    }

    public func setFanAuto(index: Int?) throws {
        let data = try PulseXPCCoding.encode(SetFanAutoRequestDTO(index: index))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setFanAuto(data, withReply: reply)
        }
    }

    /// `temporary`: a stress test's profile under test (see `SetFanProfileRequestDTO`).
    public func setFanProfile(_ name: String, temporary: Bool = false) throws {
        let data = try PulseXPCCoding.encode(SetFanProfileRequestDTO(name: name, temporary: temporary ? true : nil))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setFanProfile(data, withReply: reply)
        }
    }

    /// Ends a stress or fan test: what it replaced comes back (`name` if the
    /// daemon has nothing on record).
    public func endTemporaryProfile(restoring name: String) throws {
        let data = try PulseXPCCoding.encode(SetFanProfileRequestDTO(name: name, endsTemporary: true))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setFanProfile(data, withReply: reply)
        }
    }

    public func reloadConfig() throws {
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.reloadConfig(withReply: reply)
        }
    }

    func call<T: Decodable>(
        _ body: (PulseDaemonXPCProtocol, @escaping (Data?, String?) -> Void) -> Void
    ) throws -> T {
        // Note: the connection is resumed exactly once in init. Resuming an already
        // active NSXPCConnection is an over-resume and traps (SIGTRAP).
        let semaphore = DispatchSemaphore(value: 0)
        let box = XPCResultBox()
        let kind = serviceKind

        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == 4099 || nsError.code == 4097 {
                // Connection invalidated (4099) or interrupted before a reply (4097): the
                // mach service is not registered with launchd, or the daemon went away.
                box.error = Self.notRunningMessage(kind: kind)
            } else {
                box.error = String(describing: error)
            }
            box.connectionFailed = true
            semaphore.signal()
        } as? PulseDaemonXPCProtocol
        guard let proxy else {
            throw PulseClientError("Could not create XPC proxy.", isConnectionFailure: true)
        }
        body(proxy) { data, error in
            box.data = data
            box.error = error
            semaphore.signal()
        }
        // Bounded wait: never hang the CLI on a wedged daemon or undelivered message.
        if semaphore.wait(timeout: .now() + 15) == .timedOut {
            throw PulseClientError("Timed out waiting for \(ProductIdentity.daemonName) (15s). Check '\(ProductIdentity.cliName) service status'.",
                                   isConnectionFailure: true)
        }

        if let error = box.error {
            throw PulseClientError(error, isConnectionFailure: box.connectionFailed)
        }
        guard let data = box.data else {
            throw PulseClientError("Daemon returned no data.")
        }
        let result = try PulseXPCCoding.decode(T.self, from: data)
        warnOnVersionIssues(result)
        return result
    }

    /// Two stderr hints, checked once per client, both sourced from the
    /// daemon's ping (piggybacked on the command's own reply when it is a PingDTO,
    /// otherwise via one extra ping):
    ///   - version skew: brew swaps binaries but never restarts the daemon, so a
    ///     stale daemon keeps serving safety fixes that are not actually active
    ///     (observed live: a 0.1.2 daemon served a 0.1.5 CLI for three releases).
    ///   - update available: the daemon's daily check found a newer release.
    private var versionChecked = false

    private func warnOnVersionIssues<T>(_ result: T) {
        guard !versionChecked else { return }
        versionChecked = true  // set before any nested call() to prevent recursion

        let ping: PingDTO?
        if let p = result as? PingDTO {
            ping = p
        } else {
            ping = try? call { proxy, reply in
                proxy.daemonPing(withReply: reply)
            }
        }
        guard let ping else { return }

        if ping.version != PulseProtocolInfo.version, serviceKind == .app {
            // Pulse.app restarts its own service after an update; the CLI never
            // replaces it (it may even belong to another copy of Pulse).
            emit("""
            note: \(ProductIdentity.cliName) is \(PulseProtocolInfo.version) but Pulse.app's service runs \(ping.version).
            Open Pulse: it restarts its service with its own version.
            """)
        } else if ping.version != PulseProtocolInfo.version {
            if case .update = DaemonUpdateDecision.decide(daemon: ping.version, client: PulseProtocolInfo.version),
               let handler = Self.outdatedDaemonHandler, handler(ping.version) {
                // The daemon was restarted: the old connection is gone.
                connection.invalidate()
                connection = Self.makeConnection(serviceKind)
                return
            }
            emit("""
            warning: \(ProductIdentity.cliName) is \(PulseProtocolInfo.version) but the running \(ProductIdentity.daemonName) is \(ping.version).
            Install this version of the protected helper and restart the daemon:
              sudo \(ProductIdentity.cliName) service install
            """)
        } else if let latest = ping.latestVersion,
                  PulseProtocolInfo.isVersion(latest, newerThan: PulseProtocolInfo.version) {
            emit("""
            note: \(ProductIdentity.cliName) \(latest) is available (you have \(PulseProtocolInfo.version)).
            \(InstallChannel.detect(executablePath: Bundle.main.executablePath ?? CommandLine.arguments[0]).upgradeHint)
            """)
        }
    }

    /// What to do when no daemon answers: look in Pulse when the app's service
    /// is the one that does not answer or this CLI lives in the app, otherwise
    /// install the classic service.
    static func notRunningMessage(kind: DaemonServiceKind,
                                  executablePath: String = Bundle.main.executablePath ?? CommandLine.arguments[0]) -> String {
        if kind == .app {
            return "\(ProductIdentity.daemonName) is not answering. Check it in Pulse › Settings › Service, or run '\(ProductIdentity.cliName) doctor'."
        }
        if URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().path.contains(".app/Contents/") {
            return "\(ProductIdentity.daemonName) is not running. Open Pulse and install fan control from Settings › Service."
        }
        return "\(ProductIdentity.daemonName) is not running. Install it with 'sudo \(ProductIdentity.cliName) service install' (check with '\(ProductIdentity.cliName) service status')."
    }

    private func emit(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n\n").utf8))
    }
}

private final class XPCResultBox: @unchecked Sendable {
    var data: Data?
    var error: String?
    var connectionFailed = false
}
