/// macOS's own charge limit (System Settings › Battery › Charging, macOS 26.4
/// and later), as the SMC reports it in `CHLT`. Read only: on macOS 27 the
/// SMC refuses charging writes even to root, so this is what limits charging.
///
/// Observed on a MacBook Pro M1 Pro, macOS 27.2: `50 05 05` with the limit at
/// 80%. Only the first byte is understood; 100 or anything implausible means
/// no limit.
public enum SystemChargeLimit {
    public static let key = "CHLT"

    public static func percent(fromBytes bytes: [UInt8]) -> Int? {
        guard let first = bytes.first, (50...99).contains(first) else { return nil }
        return Int(first)
    }
}
