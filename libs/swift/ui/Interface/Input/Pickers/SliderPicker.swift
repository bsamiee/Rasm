internal import Color
public import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SliderPicker<ID: Hashable, Options: View>: View {
    private let title: LocalizedStringResource

    @Binding private var selection: ID

    private let options: Options

    public init(_ title: LocalizedStringResource, selection: Binding<ID>, @ContentBuilder options: () -> Options) { (self.title, _selection, self.options) = (title, selection, options()) }

    public var body: some View {
        Group(subviews: options) { options in
            let tagged = options.lazy.compactMap { option in option.containerValues.tag(for: ID.self).map { ($0, option) } }
            let choices = OrderedDictionary(tagged, uniquingKeysWith: { first, next in first.containerValues.unavailableOption != nil && next.containerValues.unavailableOption == nil ? next : first })
            let current = choices[selection]
            let explain = (current ?? (choices.count == 1 ? choices.values.first : nil))?.containerValues.unavailableOption
            let isLocked = explain != nil
            LabeledContent {
                switch choices.count {
                case 0: Text(.noOptions).foregroundStyle(.theme(.secondary))
                case 1:
                    let only = choices.elements[0]
                    switch (current, explain) {
                    case (nil, nil):
                        Button {
                            $selection.commit(only.key)
                        } label: {
                            only.value
                        }
                    case (.some, _), (_, .some): only.value.disabled(isLocked)
                    }
                default:
                    slider(over: choices, at: choices.index(forKey: selection))
                    current?.allowsHitTesting(false).focusable(false).disabled(isLocked).accessibilityHidden(true)
                }
                !choices.isEmpty && current == nil ? unavailable : nil
                explain.map { Button(.unavailable, action: $0.value) }
            } label: {
                Text(title)
            }
        }
    }

    private var unavailable: some View { Text(.unavailable).foregroundStyle(.theme(.secondary)) }

    private func slider(over choices: OrderedDictionary<ID, Subview>, at current: Int?) -> some View {
        let enabled = choices.values.indices.filter { choices.values[$0].containerValues.unavailableOption == nil }
        let place = current ?? enabled.first ?? 0
        let isOffered = current.map(enabled.contains) == true
        let position = Binding<Double>(
            get: { @MainActor in Double(place) },
            set: { @MainActor value, transaction in
                let target = value.rounded()
                let next = target < Double(place) ? enabled.last { Double($0) <= target } : enabled.first { Double($0) >= target }
                let index = next ?? (current == nil ? enabled.first : nil)
                $selection.transaction(transaction).commit(index.map { choices.keys[$0] } ?? selection)
            })
        return Slider(value: position, in: 0...Double(choices.count - 1), step: 1) {
            Text(title)
        } currentValueLabel: {
            current.map { index in choices.values[index] }
            isOffered ? nil : Text(.unavailable)
        } tick: { value in
            SliderTick(value)
        }.labelsHidden().disabled(enabled.isEmpty).accessibilityAdjustableAction { direction in
            let next = direction == .increment ? enabled.first { $0 > (current ?? -1) } : enabled.last { $0 < (current ?? choices.count) }
            $selection.commit(next.map { choices.keys[$0] } ?? selection)
        }
    }
}
