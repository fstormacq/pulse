import SwiftUI

/// The menu bar's readings as a row of buttons, in the order they appear:
/// drag one to move it, click it to choose its format or remove it, `+` to add
/// one. In two rows (stacked), the readings fill each column top to bottom.
struct ReadingsEditor: View {
    @Binding var readings: [MenuBarReading]
    /// Items this Mac can show (no fan on a fanless Mac).
    let offered: [MenuBarItem]
    @State private var dropTarget: MenuBarItem?
    @State private var dropAtEnd = false

    private var shown: [MenuBarReading] { readings.filter { offered.contains($0.item) } }
    private var addable: [MenuBarItem] { offered.filter { item in !readings.contains { $0.item == item } } }

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                ForEach(shown) { reading in
                    ReadingButton(reading: reading, readings: $readings)
                        .draggable(reading.item.rawValue)
                        .dropDestination(for: String.self) { names, _ in
                            move(names.first, before: reading.item)
                        } isTargeted: { targeted in
                            if targeted { dropTarget = reading.item } else if dropTarget == reading.item { dropTarget = nil }
                        }
                        .overlay(alignment: .leading) {
                            if dropTarget == reading.item { InsertionMark().offset(x: -4) }
                        }
                }
                if !addable.isEmpty {
                    Menu {
                        ForEach(addable) { item in
                            Button(item.title) { readings.append(MenuBarReading(item)) }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Add a reading")
                    .accessibilityLabel("Add a reading")
                }
            }
            // The rest of the row takes a drop as "move to the end".
            .padding(.trailing, 12)
            .contentShape(Rectangle())
            .dropDestination(for: String.self) { names, _ in
                move(names.first, before: nil)
            } isTargeted: { dropAtEnd = $0 }
            .overlay(alignment: .trailing) {
                if dropAtEnd && dropTarget == nil { InsertionMark() }
            }
        } label: {
            Text("Show")
            Text(shown.isEmpty ? "No reading: the icon alone." : "Drag to reorder, click to change the format.")
        }
    }

    /// Moves the dragged reading before `target`, or to the end.
    private func move(_ name: String?, before target: MenuBarItem?) -> Bool {
        dropTarget = nil
        dropAtEnd = false
        guard let item = name.flatMap(MenuBarItem.init), item != target,
              let from = readings.firstIndex(where: { $0.item == item }) else { return false }
        var next = readings
        let moved = next.remove(at: from)
        let to = target.flatMap { target in next.firstIndex { $0.item == target } } ?? next.endIndex
        next.insert(moved, at: to)
        guard next != readings else { return false }
        withAnimation(.snappy) { readings = next }
        return true
    }
}

/// Where a dragged reading will land.
private struct InsertionMark: View {
    var body: some View {
        Capsule().fill(Color.accentColor).frame(width: 3, height: 20)
    }
}

/// One reading: a button that opens its options. A plain button (not a menu)
/// so it can also be dragged.
private struct ReadingButton: View {
    let reading: MenuBarReading
    @Binding var readings: [MenuBarReading]
    @State private var editing = false

    private var index: Int? { readings.firstIndex { $0.item == reading.item } }

    var body: some View {
        Button(reading.buttonTitle) { editing.toggle() }
            .help(reading.item.title)
            .popover(isPresented: $editing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(reading.item.title).font(.headline)
                    if reading.item.formats.count > 1 {
                        Picker("Show as", selection: format) {
                            ForEach(reading.item.formats) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    HStack {
                        // Reordering without a mouse drag (keyboard, VoiceOver).
                        Button { shift(by: -1) } label: { Image(systemName: "arrow.left") }
                            .disabled(index == 0)
                            .help("Move left")
                            .accessibilityLabel("Move left")
                        Button { shift(by: 1) } label: { Image(systemName: "arrow.right") }
                            .disabled(index == readings.count - 1)
                            .help("Move right")
                            .accessibilityLabel("Move right")
                        Spacer(minLength: 24)
                        Button("Remove", role: .destructive) {
                            editing = false
                            readings.removeAll { $0.item == reading.item }
                        }
                    }
                }
                .padding(14)
                .frame(minWidth: 240)
            }
    }

    private var format: Binding<ReadingFormat> {
        Binding {
            reading.format
        } set: { format in
            guard let index else { return }
            readings[index].format = format
        }
    }

    private func shift(by offset: Int) {
        guard let index, readings.indices.contains(index + offset) else { return }
        readings.swapAt(index, index + offset)
    }
}
