import Foundation

public struct SMCtlClientError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    /// The daemon could not be reached (not running, connection lost, no reply),
    /// as opposed to an error the daemon replied with. Only then is the
    /// connection worth recreating.
    public let isConnectionFailure: Bool

    public init(_ message: String, isConnectionFailure: Bool = false) {
        self.message = message
        self.isConnectionFailure = isConnectionFailure
    }

    public var errorDescription: String? { message }
}
