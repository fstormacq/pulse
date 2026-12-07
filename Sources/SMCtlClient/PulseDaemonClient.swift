import Foundation
import PolicyEngine
import SMCtlProtocol

/// Pulse calls on the shared daemon connection.
extension DaemonClient {
    /// Pulse.app's service only (`TelemetryDTO.service` present): hands the fans
    /// back and exits; launchd starts the app's current `pulsed` again.
    public func restartService() throws {
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.restartService(withReply: reply)
        }
    }

    /// Pulse.app's service only: links /usr/local/bin/pulse to the app's CLI.
    public func installCommandLineTool() throws -> CommandLineToolDTO {
        try call { proxy, reply in
            proxy.installCommandLineTool(withReply: reply)
        }
    }

    /// Hands the fans back and removes what root owns ("Uninstall completely").
    public func removePulse() throws -> RemovalDTO {
        try call { proxy, reply in
            proxy.removePulse(withReply: reply)
        }
    }

    public func getTelemetry() throws -> TelemetryDTO {
        try call { proxy, reply in
            proxy.getTelemetry(withReply: reply)
        }
    }

    public func listFanCurves() throws -> FanCurveListDTO {
        try call { proxy, reply in
            proxy.listFanCurves(withReply: reply)
        }
    }

    public func upsertFanCurve(_ spec: FanCurveSpec, activate: Bool = false) throws {
        let data = try SMCtlProtocolCoding.encode(UpsertFanCurveRequestDTO(spec: spec, activate: activate))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.upsertFanCurve(data, withReply: reply)
        }
    }

    /// `onBattery` sets the battery interval; `nil` there means "same as on the adapter".
    public func setSamplingInterval(seconds: Int?, onBattery: Bool = false) throws {
        let data = try SMCtlProtocolCoding.encode(SetSamplingIntervalRequestDTO(seconds: seconds, onBattery: onBattery))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setSamplingInterval(data, withReply: reply)
        }
    }

    public func deleteFanCurve(named name: String) throws {
        let data = try SMCtlProtocolCoding.encode(DeleteFanCurveRequestDTO(name: name))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.deleteFanCurve(data, withReply: reply)
        }
    }

    /// Only for a daemon whose telemetry has a `fanLease`: older ones do not
    /// know the method.
    public func setFanLease(_ action: FanLeaseAction) throws {
        let data = try SMCtlProtocolCoding.encode(FanLeaseRequestDTO(action: action))
        let _: EmptyResponseDTO = try call { proxy, reply in
            proxy.setFanLease(data, withReply: reply)
        }
    }
}
