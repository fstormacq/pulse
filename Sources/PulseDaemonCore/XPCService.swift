import Darwin
import Foundation
import OSLog
import ProductIdentity
import PulseProtocol

private let logger = Logger(subsystem: ProductIdentity.logSubsystem, category: "daemon")
/// Resolved once at startup; non-nil iff this binary is Developer ID signed.
private let enforcedTeamID = CodeSignPolicy.ownTeamID()

final class XPCService: NSObject, PulseDaemonXPCProtocol {
    let daemon: PulseDaemon
    private weak var connection: NSXPCConnection?
    let owner: UUID

    init(daemon: PulseDaemon, connection: NSXPCConnection, owner: UUID) {
        self.daemon = daemon
        self.connection = connection
        self.owner = owner
    }

    func daemonPing(withReply reply: @escaping (Data?, String?) -> Void) {
        send(daemon.ping(), reply)
    }

    func getBatteryStatus(withReply reply: @escaping (Data?, String?) -> Void) {
        send(daemon.batteryStatus(), reply)
    }

    func getFans(withReply reply: @escaping (Data?, String?) -> Void) {
        send(daemon.fansStatus(), reply)
    }

    func getCapabilities(withReply reply: @escaping (Data?, String?) -> Void) {
        send(daemon.capabilitiesDTO(), reply)
    }

    func getDaemonStatus(withReply reply: @escaping (Data?, String?) -> Void) {
        send(daemon.daemonStatus(), reply)
    }

    func setChargeLimit(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(SetChargeLimitRequestDTO.self, from: requestData)
            try daemon.setChargeLimit(request.limit, forceDischarge: request.forceDischarge ?? false)
        }
    }

    func setFanManual(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(SetFanManualRequestDTO.self, from: requestData)
            try daemon.setFanManual(index: request.index, rpm: request.rpm, force: request.force,
                                    temporaryFor: request.temporary == true ? owner : nil)
        }
    }

    func setFanAuto(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(SetFanAutoRequestDTO.self, from: requestData)
            try daemon.setFanAuto(index: request.index)
        }
    }

    func setFanProfile(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(SetFanProfileRequestDTO.self, from: requestData)
            if request.endsTemporary == true {
                try daemon.endTemporaryProfile(owner: owner, fallback: request.name)
            } else {
                try daemon.setFanProfile(request.name, temporaryFor: request.temporary == true ? owner : nil)
            }
        }
    }

    func setChargingEnabled(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(SetEnabledRequestDTO.self, from: requestData)
            try daemon.setChargingEnabled(request.enabled)
        }
    }

    func setAdapterEnabled(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(SetEnabledRequestDTO.self, from: requestData)
            try daemon.setAdapterEnabled(request.enabled, dischargeTarget: request.dischargeTarget, owner: owner)
        }
    }

    func reloadConfig(withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            daemon.reloadConfig()
        }
    }

    func getTelemetry(withReply reply: @escaping (Data?, String?) -> Void) {
        let telemetry = daemon.telemetry(leaseOwner: owner)
        samplingLogger.debug("Served sample \(telemetry.sampleID ?? 0, privacy: .public) to pid \(self.connection?.processIdentifier ?? 0, privacy: .public)")
        send(telemetry, reply)
    }

    func listFanCurves(withReply reply: @escaping (Data?, String?) -> Void) {
        send(daemon.listFanCurves(), reply)
    }

    func upsertFanCurve(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(UpsertFanCurveRequestDTO.self, from: requestData)
            try daemon.upsertFanCurve(request.spec, activate: request.activate)
        }
    }

    func deleteFanCurve(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(DeleteFanCurveRequestDTO.self, from: requestData)
            try daemon.deleteFanCurve(named: request.name)
        }
    }

    func setSamplingInterval(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(SetSamplingIntervalRequestDTO.self, from: requestData)
            try daemon.setSamplingInterval(request.seconds, onBattery: request.onBattery)
        }
    }

    func setFanLease(_ requestData: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            let request = try PulseXPCCoding.decode(FanLeaseRequestDTO.self, from: requestData)
            try daemon.setFanLease(request.action, owner: owner)
        }
    }

    func restartService(withReply reply: @escaping (Data?, String?) -> Void) {
        doWrite(reply) {
            try daemon.restartService()
        }
    }

    func removePulse(withReply reply: @escaping (Data?, String?) -> Void) {
        do {
            try authorizeWrite()
            send(try daemon.removePulse(), reply)
        } catch {
            reply(nil, String(describing: error))
        }
    }

    func installCommandLineTool(withReply reply: @escaping (Data?, String?) -> Void) {
        do {
            try authorizeWrite()
            send(try daemon.installCommandLineTool(), reply)
        } catch {
            reply(nil, String(describing: error))
        }
    }

    func doWrite(_ reply: @escaping (Data?, String?) -> Void, _ body: () throws -> Void) {
        do {
            try authorizeWrite()
            try body()
            send(EmptyResponseDTO(), reply)
        } catch {
            reply(nil, String(describing: error))
        }
    }

    func authorizeWrite() throws {
        guard let connection else {
            throw DaemonError.unauthorized
        }
        let uid = connection.effectiveUserIdentifier
        guard uid == 0 || Self.userIsAdmin(uid) else {
            throw DaemonError.unauthorized
        }
        // Team ID enforcement: active whenever the daemon itself is Developer ID
        // signed. Unsigned/source builds cannot enforce this by construction and
        // rely on the euid gate above (see CodeSignPolicy).
        if let teamID = enforcedTeamID {
            guard CodeSignPolicy.clientMatches(teamID: teamID, connection: connection) else {
                logger.error("Rejected write from pid \(connection.processIdentifier, privacy: .public): client not signed with team \(teamID, privacy: .public)")
                throw DaemonError.untrustedClient
            }
        }
    }

    static func userIsAdmin(_ uid: uid_t) -> Bool {
        guard let admin = getgrnam("admin") else {
            return false
        }
        guard let passwd = getpwuid(uid) else {
            return false
        }

        var count: Int32 = 64
        var groups = [gid_t](repeating: 0, count: Int(count))
        // bitPattern: system accounts use "negative" ids (nobody's gid -2 is
        // 4294967294 as gid_t); a checked Int32() conversion traps on them.
        let baseGroup = Int32(bitPattern: passwd.pointee.pw_gid)
        let result = groups.withUnsafeMutableBufferPointer { buffer in
            getgrouplist(passwd.pointee.pw_name, baseGroup, buffer.baseAddress, &count)
        }
        if result == -1 {
            groups = [gid_t](repeating: 0, count: Int(count))
            _ = groups.withUnsafeMutableBufferPointer { buffer in
                getgrouplist(passwd.pointee.pw_name, baseGroup, buffer.baseAddress, &count)
            }
        }
        return groups.prefix(Int(count)).contains(admin.pointee.gr_gid)
    }

    private func send<T: Encodable>(_ value: T, _ reply: @escaping (Data?, String?) -> Void) {
        do {
            reply(try PulseXPCCoding.encode(value), nil)
        } catch {
            reply(nil, String(describing: error))
        }
    }
}

public final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let daemon: PulseDaemon

    public init(daemon: PulseDaemon) {
        self.daemon = daemon
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let owner = UUID()
        let daemon = self.daemon
        connection.exportedInterface = NSXPCInterface(with: PulseDaemonXPCProtocol.self)
        connection.exportedObject = XPCService(daemon: daemon, connection: connection, owner: owner)
        // Whatever ends the connection (quit, crash, kill -9, the app trashed)
        // ends what it owned: a foreground discharge and a fan lease.
        connection.invalidationHandler = { [weak daemon] in
            daemon?.cancelForegroundDischarge(owner: owner)
            daemon?.fanLeaseConnectionEnded(owner: owner)
        }
        connection.interruptionHandler = { [weak daemon] in
            daemon?.cancelForegroundDischarge(owner: owner)
            daemon?.fanLeaseConnectionEnded(owner: owner)
        }
        connection.resume()
        return true
    }
}

/// Startup-mode banner, emitted once the daemon is listening.
public func daemonLogStartupMode() {
    if let enforcedTeamID {
        logger.notice("\(ProductIdentity.daemonName, privacy: .public) started; XPC write authorization requires team \(enforcedTeamID, privacy: .public)")
    } else {
        logger.notice("\(ProductIdentity.daemonName, privacy: .public) started; unsigned build, XPC write authorization is euid-gated only")
    }
}
