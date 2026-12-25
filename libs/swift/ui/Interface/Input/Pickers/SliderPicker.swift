public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SliderPicker<ID: Hashable, Options: View>: View {
    private let title: LocalizedStringResource
    @Binding private var selection: ID
    private let options: Options

    public init(_ title: LocalizedStringResource, selection: Binding<ID>, @ContentBuilder options: () -> Options) { (self.title, _selection, self.options) = (title, selection, options()) }

    public var body: some View {
        Group(subviews: options) { options in
            let chosen = options.firstIndex { option in option.containerValues.tag(for: ID.self) == selection }
            LabeledContent {
                options.count > 1 ? slider(over: options, at: chosen) : nil
                ZStack(alignment: .leading) {
                    ForEach(options.enumerated(), id: \.offset) { index, option in option.opacity(index == chosen ? 1 : 0).accessibilityHidden(index != chosen || options.count > 1) }
                }
            } label: {
                Text(title)
            }
        }
    }

    private func slider(over options: SubviewsCollection, at chosen: Int?) -> some View {
        let position = Binding {
            Double(chosen ?? 0)
        } set: { position in
            let option = options[Int(position.rounded())].containerValues
            switch (option.unavailableOption, option.tag(for: ID.self)) {
            case (nil, let id?): $selection.commit(id)
            case (nil, nil), (.some, _): ()
            }
        }
        return Slider(value: position, in: 0...Double(options.count - 1), step: 1) {
            Text(title)
        } currentValueLabel: {
            chosen.map { index in options[index] }
        } tick: { value in
            SliderTick(value)
        }.labelsHidden()
    }
}
