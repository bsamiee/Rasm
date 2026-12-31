internal import Algorithms
internal import Color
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
            let tagged = options.compactMap { option in option.containerValues.tag(for: ID.self).map { Choice(id: $0, label: option, explain: option.containerValues.unavailableOption?.value) } }
            let choices = tagged.uniqued(on: \.id)
            let current = choices.firstIndex { $0.id == selection }
            LabeledContent {
                switch choices.count {
                case 0: Text(.noOptions).foregroundStyle(.theme(.secondary))
                case 1:
                    let only = choices[0]
                    switch (current, only.explain) {
                    case (nil, nil):
                        unavailable
                        Button {
                            $selection.commit(only.id)
                        } label: {
                            only.label
                        }
                    default:
                        current == nil ? unavailable : nil
                        only.label.disabled(only.explain != nil)
                    }
                default:
                    slider(over: choices, at: current)
                    switch current {
                    case let index?: choices[index].label.allowsHitTesting(false).focusable(false).disabled(choices[index].explain != nil).accessibilityHidden(true)
                    case nil: unavailable
                    }
                }
                (current.map { choices[$0] } ?? choices.first).flatMap { choice in choice.explain.map { explain in Button(.unavailable, action: explain) } }
            } label: {
                Text(title)
            }
        }
    }

    private var unavailable: some View { Text(.unavailable).foregroundStyle(.theme(.secondary)) }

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
        }.labelsHidden().disabled(enabled.isEmpty).accessibilityAdjustableAction { direction in
            let next = direction == .increment ? enabled.first { $0 > (current ?? -1) } : enabled.last { $0 < (current ?? choices.count) }
            next.map { index in $selection.commit(choices[index].id) }
        }
    }
}
