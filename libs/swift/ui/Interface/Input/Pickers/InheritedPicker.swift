internal import Algorithms
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct InheritedPicker<Value: Hashable>: View {
    private let title: LocalizedStringResource

    @Binding private var selection: Value?

    private let inherited: Value?
    private let values: [Value]
    private let label: (Value) -> Text

    public init(_ title: LocalizedStringResource, selection: Binding<Value?>, inherited: Value? = nil, values: [Value], label: @escaping (Value) -> Text) {
        (self.title, _selection, self.inherited, self.values, self.label) = (title, selection, inherited, Array(values.uniqued()), label)
    }

    public var body: some View {
        Picker(title, selection: $selection) {
            (inherited.map { value in Text("Inherit (\(label(value)))", bundle: .module) } ?? Text(.inherit)).tag(Value?.none)
            selection.flatMap { current in values.contains(current) ? nil : label(current).tag(current).disabled(true).accessibilityValue(Text(.unavailable)) }
            ForEach(values, id: \.self, content: label)
        }
    }
}
