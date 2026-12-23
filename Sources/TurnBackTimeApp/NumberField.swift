import SwiftUI

/// A number to type, with buttons for the next and previous one.
struct NumberField: View {
    var title: String
    var unit: String
    @Binding var value: Int
    var range: ClosedRange<Int>
    /// The buttons go to multiples of this.
    var step = 1
    @State private var text = ""
    @FocusState private var isEditing: Bool

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 6) {
                TextField(title, text: $text).labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).monospacedDigit()
                    .frame(width: 58).focused($isEditing)
                Text(value == 1 ? unit : unit + "s").foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
                Stepper(title) { move(up: true) } onDecrement: { move(up: false) }.labelsHidden()
            }
        }
        .onAppear { text = String(value) }
        // Not only at the end: a click on Save doesn't end the typing.
        .onChange(of: text) {
            guard let new = Self.read(text, range) else { return }
            value = new
            if new != Int(text) { text = String(new) }
        }
        .onChange(of: value) { if Int(text) != value { text = String(value) } }
        .onChange(of: isEditing) { if !isEditing { text = String(value) } }  // when it was left empty
    }

    private func move(up: Bool) { value = Self.next(value, up: up, step, range) }

    /// Nil when it isn't a number (yet).
    static func read(_ text: String, _ range: ClosedRange<Int>) -> Int? {
        let digits = text.filter(\.isNumber)
        guard !digits.isEmpty else { return nil }
        return min(max(Int(digits) ?? range.upperBound, range.lowerBound), range.upperBound)
    }

    static func next(_ value: Int, up: Bool, _ step: Int, _ range: ClosedRange<Int>) -> Int {
        let new = up ? (value / step + 1) * step : (value - 1) / step * step
        return min(max(new, range.lowerBound), range.upperBound)
    }
}
