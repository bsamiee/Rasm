internal import Foundation
internal import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParameterControl: View {
    private let parameter: RecordParameter
    private let title: String
    @Edited private var value: Double

    public init(_ parameter: RecordParameter, titled title: String? = nil, value: Binding<Double>, onEditingChanged: @escaping (Bool) -> Void = { _ in }) {
        (self.parameter, self.title, _value) = (parameter, title ?? parameter.title, Edited(value, onEditingChanged: onEditingChanged))
    }

    private var step: Double? { parameter.isWhole ? abs(parameter.shown(parameter.usual.lowerBound + 1) - parameter.shown(parameter.usual.lowerBound)) : nil }

    public var body: some View {
        let title = LocalizedStringResource(String.LocalizationValue(title))
        let shown = $value.map({ stored in parameter.shown(stored) }) { number, _ in parameter.stored(number) }
        let (track, limits) = (NumericScale(in: parameter.shown(parameter.usual), step: step), parameter.shown(parameter.limits))
        let unit = Text(verbatim: parameter.symbol)
        Group {
            if track.isBounded, !parameter.isSeed {
                ValueSlider(title, value: shown, scale: track, limits: limits, unit: unit)
            } else {
                LabeledContent {
                    NumberField(title, value: shown, scale: NumericScale(in: limits, step: step), unit: unit)
                } label: {
                    Text(title)
                }
            }
        }.help(Text(verbatim: parameter.meaning)).accessibilityHint(Text(verbatim: parameter.meaning))
    }
}

extension ParameterControl {
    public init?<Record: ListedRecord & BitwiseCopyable>(
        _ member: WritableKeyPath<Record, Float>, of record: Binding<Record>, titled title: String? = nil, onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        switch Record.parameter(member) {
        case let parameter?:
            let value = Binding(
                get: { Double(record.wrappedValue[keyPath: member]) }, set: { number, transaction in record.transaction(transaction).wrappedValue[keyPath: member] = Float(number) })
            self.init(parameter, titled: title, value: value, onEditingChanged: onEditingChanged)
        case nil: return nil
        }
    }
}
