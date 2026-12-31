internal import Algorithms
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SliderPicker<ID: Hashable, Options: View>: View {
    private struct Choice: Identifiable {
        let id: ID
        let label: Subview
        let explain: (@MainActor () -> Void)?
    }

    private let title: LocalizedStringResource

    @Binding private var selection: ID

    private let options: Options

    public init(_ title: LocalizedStringResource, selection: Binding<ID>, @ContentBuilder options: () -> Options) { (self.title, _selection, self.options) = (title, selection, options()) }

    public var body: some View {
        Group(subviews: options) { options in
            let tagged = options.compactMap { option in option.containerValues.tag(for: ID.self).map { Choice(id: $0, label: option, explain: option.containerValues.unavailableOption) } }
            let choices = Array(tagged.uniqued(on: \.id))
            let current = choices.firstIndex { $0.id == selection }
            LabeledContent {
                if choices.count > 1 {
                    slider(over: choices, at: current)
                    ZStack(alignment: .leading) {
                        ForEach(choices) { choice in
                            let isSelected = choice.id == selection
                            choice.label.opacity(isSelected ? 1 : 0).allowsHitTesting(false).focusable(false).disabled(!isSelected || choice.explain != nil).accessibilityHidden(true)
                        }
                        current == nil ? unavailable : nil
                    }
                } else {
                    choices.isEmpty ? Text(.noOptions).foregroundStyle(.secondary) : current == nil ? unavailable : nil
                    ForEach(choices) { only in
                        if current == nil, only.explain == nil {
                            Button {
                                $selection.commit(only.id)
                            } label: {
                                only.label
                            }
                        } else {
                            only.label.disabled(only.explain != nil)
                        }
                    }
                }
                (current.map { choices[$0] } ?? choices.first).flatMap { choice in choice.explain.map { explain in Button(.unavailable, action: explain) } }
            } label: {
                Text(title)
            }
        }
    }

    private var unavailable: Text { Text(.unavailable).foregroundStyle(.secondary) }

    private func slider(over choices: [Choice], at current: Int?) -> some View {
        let enabled = choices.indices.filter { choices[$0].explain == nil }
        let place = current ?? enabled.first ?? 0
        let isOffered = current.map(enabled.contains) == true
        let position = Binding<Double>(
            get: { @MainActor in Double(place) },
            set: { @MainActor value, transaction in
                let target = value.rounded()
                let next = target < Double(place) ? enabled.last { Double($0) <= target } : enabled.first { Double($0) >= target }
                next.map { index in $selection.transaction(transaction).commit(choices[index].id) }
            })
        return Slider(value: position, in: 0...Double(choices.count - 1), step: 1) {
            Text(title)
        } currentValueLabel: {
            current.map { index in choices[index].label }
            isOffered ? nil : Text(.unavailable)
        } tick: { value in
            SliderTick(value)
        }.labelsHidden().disabled(enabled.isEmpty)
    }
}
