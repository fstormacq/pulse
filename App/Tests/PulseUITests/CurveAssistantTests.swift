import Foundation
import PolicyEngine
import Testing
@testable import PulseUI

@MainActor
struct CurveAssistantTests {
    let range = FanSpeedRange(minimumRPM: 1000, maximumRPM: 4900)

    @Test func startsWithAValidCurveThatIsNoPresetsCopy() {
        let assistant = CurveAssistant(range: range)
        #expect(assistant.step == .shape)
        #expect(assistant.draft.validationError == nil)
        #expect(!assistant.draft.isDirty)
        #expect(assistant.source == .both)
        #expect(assistant.aggregation == .hottestGroup)
        #expect(assistant.pace == .normal)
        #expect(assistant.draft.spec.label == nil)
    }

    @Test func stepsGoForwardOneByOneAndBackAnywhere() {
        let assistant = CurveAssistant(range: range)
        #expect(!assistant.canGoBack)
        assistant.go(to: .name)
        #expect(assistant.step == .shape, "later steps are reached with Continue")
        for _ in 0..<5 { assistant.next() }
        #expect(assistant.step == .name, "stops at the last step")
        assistant.back()
        #expect(assistant.step == .response)
        assistant.go(to: .shape)
        #expect(assistant.step == .shape)
    }

    @Test func everyCombinationOfAnswersIsAValidCurve() {
        for kind in FanCurveShapeKind.allCases {
            for source in CurveSource.allCases {
                for aggregation in FanCurveAggregation.choices {
                    for pace in CurvePace.allCases {
                        let assistant = CurveAssistant(range: range)
                        assistant.choose(kind)
                        assistant.choose(aggregation)
                        assistant.choose(source)
                        assistant.choose(pace)
                        #expect(assistant.kind == kind)
                        #expect(assistant.source == source)
                        #expect(assistant.aggregation == aggregation, "kept when the sensors change")
                        #expect(assistant.pace == pace)
                        #expect(assistant.draft.validationError == nil)
                        #expect(Set(assistant.draft.spec.sensors) == Set(source.groups.map(\.pattern)))
                    }
                }
            }
        }
    }

    @Test func aSingleGroupOffersNoTwoIdenticalChoices() {
        let assistant = CurveAssistant(range: range)
        #expect(assistant.inputs.map(\.aggregation) == FanCurveAggregation.choices)
        assistant.choose(FanCurveAggregation.average)
        assistant.choose(CurveSource.gpu)
        #expect(assistant.inputs.map(\.title) == ["GPU average", "Hottest GPU sensor"])
        #expect(assistant.inputs.filter { assistant.isSelected($0) }.map(\.title) == ["GPU average"],
                "Average, chosen before, is the same temperature")
        assistant.choose(FanCurveAggregation.hottest)
        #expect(assistant.inputs.filter { assistant.isSelected($0) }.map(\.title) == ["Hottest GPU sensor"])
    }

    @Test func answersSurviveGoingBack() {
        let assistant = CurveAssistant(range: range)
        assistant.choose(.exponential)
        assistant.next()
        assistant.choose(CurveSource.gpu)
        assistant.back()
        #expect(assistant.kind == .exponential)
        assistant.choose(.linear)
        #expect(assistant.source == .gpu)
    }

    @Test func advancedValuesUnselectThePace() {
        let assistant = CurveAssistant(range: range)
        assistant.editor.edit("Change Hysteresis") { $0.setHysteresis(7) }
        #expect(assistant.pace == nil)
        assistant.choose(CurvePace.quick)
        #expect(assistant.pace == .quick)
    }

    @Test func nothingIsSavedBeforeTheEnd() async throws {
        let store = await PulseStore.preview(samples: 2)
        let before = store.curveEntries
        let assistant = CurveAssistant(range: range)
        for _ in 0..<3 { assistant.next() }
        await store.refresh(forceLists: true)
        #expect(store.curveEntries == before)
        #expect(!assistant.canCreate, "needs a name")
        #expect(await assistant.finish(in: store, activate: true) == nil)

        assistant.label = "Late night"
        let name = await assistant.finish(in: store, activate: true)
        #expect(name == "late-night")
        #expect(store.activeProfile == "late-night")
        let saved = try #require(store.curveEntries.first { $0.spec.name == "late-night" })
        #expect(!saved.builtin)
        #expect(saved.spec.label == "Late night")
        #expect(saved.spec.aggregation == .hottestGroup)
    }

    @Test func aFailedSaveKeepsTheAnswersAndSaysWhy() async {
        let service = SampleService()
        let store = await PulseStore.preview(service, samples: 2)
        let assistant = CurveAssistant(range: range)
        assistant.choose(.steps)
        assistant.label = "Try"
        service.refusesWrites = true
        #expect(await assistant.finish(in: store, activate: false) == nil)
        #expect(assistant.error != nil)
        #expect(store.actionError == nil, "shown in the sheet, not in the popover")
        #expect(assistant.kind == .steps)
        #expect(!assistant.saving)
    }

    @Test func theSummaryNamesWhatTheCurveFollows() {
        let assistant = CurveAssistant(range: range)
        #expect(CurveSummary.sentence(assistant.draft.spec, range: range)
                == "S-curve, 60–100 °C, 0–100 %, steepness 8. Follows the higher of the CPU and GPU averages. "
                + ResponseSummary.text(assistant.draft.spec, range: range))
        assistant.choose(CurveSource.gpu)
        #expect(CurveSummary.listens(assistant.draft.spec) == "the GPU average")
        assistant.choose(FanCurveAggregation.hottest)
        #expect(CurveSummary.listens(assistant.draft.spec) == "the hottest GPU sensor")
        #expect(CurveSummary.listens(FanCurvePresets.silent) == "the hottest sensor")
    }
}
