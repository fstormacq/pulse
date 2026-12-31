import PolicyEngine

extension FanCurveSpec {
    /// A curve with known values for the editor's tests: tuning a preset must
    /// not break them.
    static let sample = FanCurveSpec(
        name: "sample", label: "Sample",
        shape: try! FanCurveShape(kind: .sigmoid, startCelsius: 70, endCelsius: 100, steepness: 8),
        hysteresisCelsius: 3, riseRate: .percentPerSecond(3), fallRate: .percentPerSecond(1), smoothingSeconds: 6
    )
}
