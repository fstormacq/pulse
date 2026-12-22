import PolicyEngine
import Testing
@testable import PulseUI

@MainActor
struct PresetViewerTests {
    @Test func keepsTheModelUntilTheCurveOrFanRangeChanges() throws {
        let viewer = PresetViewer()
        let range = FanSpeedRange(minimumRPM: 1000, maximumRPM: 4900)
        let first = viewer.model(for: FanCurvePresets.balanced, range: range)
        #expect(viewer.model(for: FanCurvePresets.balanced, range: range) === first)

        let preset = try #require(FanCurvePresets.all.first { $0 != FanCurvePresets.balanced })
        let other = viewer.model(for: preset, range: range)
        #expect(other !== first)
        #expect(other.draft.spec == preset)

        let wider = FanSpeedRange(minimumRPM: 1000, maximumRPM: 5800)
        let back = viewer.model(for: FanCurvePresets.balanced, range: range)
        #expect(back.draft.spec == FanCurvePresets.balanced)
        #expect(viewer.model(for: FanCurvePresets.balanced, range: wider) !== back)
    }
}
