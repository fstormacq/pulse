import PolicyEngine
import SwiftUI

/// The guided creation of a curve: one question per step, with the curve and a
/// plain description of it always in view.
public struct CurveAssistantSheet: View {
    @Bindable var assistant: CurveAssistant
    let store: PulseStore
    let hasFanRange: Bool
    /// Called with the new curve's name once it is saved.
    let created: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKey.fanSpeedUnit) private var unit: FanSpeedUnit = .rpm
    @State private var advanced = false
    @FocusState private var nameFocused: Bool

    public init(assistant: CurveAssistant, store: PulseStore, hasFanRange: Bool, created: @escaping (String) -> Void) {
        self.assistant = assistant
        self.store = store
        self.hasFanRange = hasFanRange
        self.created = created
    }

    private var draft: CurveDraft { assistant.draft }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            steps
            Text(assistant.step.question).font(.title3.weight(.semibold))
            question
            EditableCurveChart(model: assistant.editor, unit: hasFanRange ? unit : .percent,
                               preview: CurvePreview.make(draft: draft, temperatures: store.telemetry?.temperatures ?? [], fan: store.fans.first),
                               editable: assistant.step == .shape)
                .frame(minHeight: 190, maxHeight: .infinity)
            Text(CurveSummary.sentence(draft.spec, range: draft.range))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let error = assistant.error ?? draft.validationError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            buttons
        }
        .padding(20)
        .frame(width: 620, height: 640)
    }

    // MARK: Steps

    private var steps: some View {
        HStack(spacing: 8) {
            ForEach(CurveAssistantStep.allCases, id: \.self) { step in
                if step != .shape {
                    Rectangle().fill(.separator).frame(width: 22, height: 1)
                }
                Button {
                    assistant.go(to: step)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: step < assistant.step ? "checkmark.circle.fill" : "\(step.rawValue + 1).circle\(step == assistant.step ? ".fill" : "")")
                        Text(step.title)
                    }
                    .foregroundStyle(step <= assistant.step ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                }
                .buttonStyle(.plain)
                // Not `disabled`, which would dim the current step.
                .allowsHitTesting(step < assistant.step)
                .accessibilityAddTraits(step == assistant.step ? .isSelected : [])
                .accessibilityLabel("Step \(step.rawValue + 1), \(step.title)")
            }
            Spacer()
        }
        .font(.callout)
    }

    @ViewBuilder
    private var question: some View {
        switch assistant.step {
        case .shape: shapeStep
        case .sensors: sensorsStep
        case .response: responseStep
        case .name: nameStep
        }
    }

    private var shapeStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            cards {
                ForEach(FanCurveShapeKind.allCases, id: \.self) { kind in
                    ChoiceCard(title: kind.title, text: kind.usage, selected: assistant.kind == kind) {
                        assistant.choose(kind)
                    } icon: {
                        ShapeIcon(kind: kind)
                    }
                }
            }
            Text("Drag the two handles to set where the ramp starts and ends.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var sensorsStep: some View {
        cards {
            ForEach(CurveSource.allCases) { source in
                ChoiceCard(title: source.title, text: source.explanation, selected: assistant.source == source) {
                    assistant.choose(source)
                }
            }
        }
    }

    private var responseStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Temperature to follow").font(.callout.weight(.medium))
            cards {
                ForEach(assistant.inputs) { input in
                    ChoiceCard(title: input.title, text: input.explanation, badge: input.aggregation == .hottestGroup ? "Recommended" : nil,
                               selected: assistant.isSelected(input)) {
                        assistant.choose(input.aggregation)
                    }
                }
            }
            Text("Speed changes").font(.callout.weight(.medium))
            cards {
                ForEach(CurvePace.allCases) { pace in
                    ChoiceCard(title: pace.title, text: pace.explanation, selected: assistant.pace == pace) {
                        assistant.choose(pace)
                    }
                }
            }
            Button("Advanced…") { advanced = true }
                .controlSize(.small)
                .popover(isPresented: $advanced, arrowEdge: .trailing) {
                    CurveSettingsForm(model: assistant.editor,
                                      allowsStopping: store.telemetry?.safety.allowsStoppingFans ?? false)
                        .frame(width: 520)
                        .padding(16)
                }
        }
    }

    /// A row of cards, all as tall as the tallest.
    private func cards(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 8, content: content)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var nameStep: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Name", text: $assistant.label, prompt: Text("Late night"))
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onAppear { nameFocused = true }
            Text("You can still change everything later in the editor.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Buttons

    private var buttons: some View {
        HStack {
            Button("Cancel", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(assistant.saving)
            Spacer()
            if assistant.saving { ProgressView().controlSize(.small) }
            Button("Back") { assistant.back() }
                .disabled(!assistant.canGoBack)
            if assistant.step == .name {
                Button("Create") { finish(activate: false) }
                    .disabled(!assistant.canCreate)
                Button("Create & Activate") { finish(activate: true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!assistant.canCreate || !store.canControlFans)
            } else {
                Button("Continue") { assistant.next() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func finish(activate: Bool) {
        Task {
            guard let name = await assistant.finish(in: store, activate: activate) else { return }
            dismiss()
            created(name)
        }
    }
}

/// One answer: a title, when to pick it, and optionally a drawing.
private struct ChoiceCard<Icon: View>: View {
    let title: String
    let text: String
    var badge: String?
    let selected: Bool
    let action: () -> Void
    @ViewBuilder var icon: Icon

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                icon
                Text(title).font(.callout.weight(.semibold))
                if let badge {
                    Text(badge).font(.caption2.weight(.medium)).foregroundStyle(.tint)
                }
                Text(text)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(selected ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.quaternary.opacity(0.5)), in: shape)
            .overlay(shape.strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: selected ? 2 : 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 8) }
}

extension ChoiceCard where Icon == EmptyView {
    init(title: String, text: String, badge: String? = nil, selected: Bool, action: @escaping () -> Void) {
        self.init(title: title, text: text, badge: badge, selected: selected, action: action) { EmptyView() }
    }
}

/// The shape drawn small, from the same function as the chart.
private struct ShapeIcon: View {
    let kind: FanCurveShapeKind

    var body: some View {
        let shape = CurveDraft.makeShape(kind: kind, start: 0, end: 1, minimum: 0, maximum: 1, steepness: nil, stepCount: 4)
        Path { path in
            for step in 0...60 {
                let x = Double(step) / 60
                let point = CGPoint(x: x * 44, y: 24 - shape.normalized(x) * 22)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        .stroke(.tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
        .frame(width: 44, height: 26)
        .accessibilityHidden(true)
    }
}
