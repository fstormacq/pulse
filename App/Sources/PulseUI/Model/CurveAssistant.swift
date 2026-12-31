import Foundation
import Observation
import PolicyEngine

/// The steps that build a new curve, in order.
public enum CurveAssistantStep: Int, CaseIterable, Comparable, Sendable {
    case shape
    case sensors
    case response
    case name

    public var title: String {
        switch self {
        case .shape: return "Shape"
        case .sensors: return "Sensors"
        case .response: return "Response"
        case .name: return "Name"
        }
    }

    public var question: String {
        switch self {
        case .shape: return "How should the fan speed up as the Mac gets warmer?"
        case .sensors: return "Which part of the chip should it listen to?"
        case .response: return "How quickly should it react?"
        case .name: return "What should this curve be called?"
        }
    }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// What the new curve listens to.
public enum CurveSource: String, CaseIterable, Identifiable, Sendable {
    case both
    case cpu
    case gpu

    public var id: String { rawValue }

    public var groups: Set<SensorGroup> {
        switch self {
        case .both: return [.cpu, .gpu]
        case .cpu: return [.cpu]
        case .gpu: return [.gpu]
        }
    }

    public var title: String {
        switch self {
        case .both: return "CPU and GPU"
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        }
    }

    public var explanation: String {
        switch self {
        case .both: return "Good for most uses. Speeds up when either of them gets hot."
        case .cpu: return "For compiling, exports and calculations. Ignores the GPU, even when it is hot."
        case .gpu: return "For games, 3D and local AI models. Ignores the CPU, even when it is hot."
        }
    }
}

/// Speed-up, slow-down, smoothing and hysteresis chosen together.
public enum CurvePace: String, CaseIterable, Identifiable, Sendable {
    case calm
    case normal
    case quick

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .calm: return "Calm"
        case .normal: return "Normal"
        case .quick: return "Quick"
        }
    }

    public var explanation: String {
        switch self {
        case .calm: return "Ignores short bursts and changes speed slowly. The least noticeable."
        case .normal: return "Follows sustained work without surging. The pace of Balanced."
        case .quick: return "Cools as soon as it warms up, and slows down sooner."
        }
    }

    /// Rates in % of the fan's range per second, smoothing in seconds, hysteresis in °C.
    var values: (rise: Double, fall: Double, smoothing: Double, hysteresis: Double) {
        switch self {
        case .calm: return (2, 1, 12, 3)
        case .normal: return (4, 1, 5, 2)
        case .quick: return (10, 4, 3, 2)
        }
    }

    func apply(to draft: inout CurveDraft) {
        draft.setRiseRate(percentPerSecond: values.rise)
        draft.setFallRate(percentPerSecond: values.fall)
        draft.setSmoothing(seconds: values.smoothing)
        draft.setHysteresis(values.hysteresis)
    }

    func matches(_ draft: CurveDraft) -> Bool {
        draft.riseRatePercent == values.rise && draft.fallRatePercent == values.fall
            && draft.spec.smoothingSeconds == values.smoothing && draft.spec.hysteresisCelsius == values.hysteresis
    }
}

/// Builds a new curve step by step. The curve lives in an editor model, so the
/// chart, its handles and the settings behave as in the Curves pane; nothing is
/// saved before `finish`.
@MainActor
@Observable
public final class CurveAssistant: Identifiable {
    public private(set) var step: CurveAssistantStep = .shape
    public let editor: CurveEditorModel
    public var label = ""
    public private(set) var saving = false
    public private(set) var error: String?

    public init(range: FanSpeedRange) {
        // Not a preset's copy: a plain ramp over the range where Apple silicon works.
        var spec = FanCurveSpec(name: Self.draftName, sensors: [SensorGroup.cpu.pattern, SensorGroup.gpu.pattern],
                                aggregation: .hottestGroup,
                                shape: CurveDraft.makeShape(kind: .sigmoid, start: 60, end: 100, minimum: 0, maximum: 1,
                                                            steepness: nil, stepCount: 4))
        var draft = CurveDraft(spec, range: range)
        CurvePace.normal.apply(to: &draft)
        spec = draft.spec
        editor = CurveEditorModel(spec: spec, range: range)
    }

    /// Replaced by a name made from the label when the curve is saved.
    static let draftName = "new-curve"

    public var draft: CurveDraft { editor.draft }

    // MARK: Steps

    public var canGoBack: Bool { step != .shape && !saving }

    public func back() {
        guard canGoBack, let previous = CurveAssistantStep(rawValue: step.rawValue - 1) else { return }
        step = previous
    }

    public func next() {
        guard let next = CurveAssistantStep(rawValue: step.rawValue + 1) else { return }
        step = next
    }

    /// Goes back to a step already seen; later ones are reached with Continue.
    public func go(to earlier: CurveAssistantStep) {
        guard earlier < step, !saving else { return }
        step = earlier
    }

    // MARK: Choices

    public var kind: FanCurveShapeKind? { draft.spec.shape?.kind }

    public func choose(_ kind: FanCurveShapeKind) { editor.setKind(kind) }

    /// nil once the sensors are something else (Advanced).
    public var source: CurveSource? {
        guard draft.customSensors.isEmpty else { return nil }
        return CurveSource.allCases.first { $0.groups == draft.sensorGroups }
    }

    public func choose(_ source: CurveSource) {
        editor.edit("Change Sensors") { $0.setSensorGroups(source.groups) }
    }

    public var aggregation: FanCurveAggregation { draft.aggregation }

    /// One way to turn the chosen sensors into a temperature.
    public struct Input: Identifiable, Equatable, Sendable {
        public let aggregation: FanCurveAggregation
        public let title: String
        public let explanation: String
        public var id: String { aggregation.rawValue }
    }

    /// With the CPU alone or the GPU alone, the hottest group and the average
    /// are the same temperature: one choice stands for both.
    public var inputs: [Input] {
        guard let source, source != .both else {
            return FanCurveAggregation.choices.map { Input(aggregation: $0, title: $0.title, explanation: $0.explanation) }
        }
        return [
            Input(aggregation: .hottestGroup, title: "\(source.title) average",
                  explanation: "The mean of the \(source.title) sensors. A single hot spot does not rev the fan."),
            Input(aggregation: .hottest, title: "Hottest \(source.title) sensor",
                  explanation: "Reacts first, and to any hot spot of the \(source.title)."),
        ]
    }

    public func isSelected(_ input: Input) -> Bool {
        if inputs.contains(where: { $0.aggregation == aggregation }) { return input.aggregation == aggregation }
        return input.aggregation == .hottestGroup
    }

    public func choose(_ aggregation: FanCurveAggregation) {
        editor.edit("Change Sensors") { $0.setAggregation(aggregation) }
    }

    /// nil once a value was changed by hand (Advanced).
    public var pace: CurvePace? { CurvePace.allCases.first { $0.matches(draft) } }

    public func choose(_ pace: CurvePace) {
        editor.edit("Change Response") { pace.apply(to: &$0) }
    }

    // MARK: End

    public var canCreate: Bool {
        !saving && CurveNaming.cleanLabel(label) != nil && draft.validationError == nil
    }

    /// Saves the curve and returns its name; nil when it failed (see `error`).
    public func finish(in store: PulseStore, activate: Bool) async -> String? {
        guard canCreate else { return nil }
        saving = true
        error = nil
        defer { saving = false }
        if let name = await store.createCurve(draft.spec, label: label, activate: activate) { return name }
        // Shown here rather than in the popover.
        error = store.actionError ?? "The curve could not be saved."
        store.actionError = nil
        return nil
    }
}

extension FanCurveShapeKind {
    /// When to pick this shape, for the assistant's cards.
    public var usage: String {
        switch self {
        case .linear: return "Rises evenly. Predictable."
        case .sigmoid: return "Calm, then a clear rise in the middle. Good for most uses."
        case .exponential: return "Quiet for as long as possible, then fast."
        case .logarithmic: return "Cools early, then levels off."
        case .steps: return "A few fixed speeds."
        }
    }
}

extension CurveSummary {
    /// The whole curve in one or two sentences.
    public static func sentence(_ spec: FanCurveSpec, range: FanSpeedRange) -> String {
        shape(spec) + ". Follows " + listens(spec) + ". " + ResponseSummary.text(spec, range: range)
    }

    /// "the higher of the CPU and GPU averages", "the hottest CPU sensor"…
    static func listens(_ spec: FanCurveSpec) -> String {
        let groups = spec.sensors.map { SensorGroupName.title(for: $0) }
        let names = groups.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
        switch spec.aggregation {
        case .hottest:
            return groups.isEmpty ? "the hottest sensor" : "the hottest \(names) sensor"
        case .hottestGroup:
            if groups.count == 1 { return "the \(names) average" }
            return groups.isEmpty ? "the highest of the group averages" : "the higher of the \(names) averages"
        case .average:
            if groups.count == 1 { return "the \(names) average" }
            return groups.isEmpty ? "the mean of all the group averages" : "the mean of the \(names) averages"
        }
    }
}
