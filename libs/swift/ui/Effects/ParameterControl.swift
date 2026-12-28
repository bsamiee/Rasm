internal import Foundation
public import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParameterControl<Parameter: ListedParameter>: View {
    private let parameter: Parameter
    private let title: String
    @Binding private var value: Double
    private let onEditingChanged: (Bool) -> Void

    public init(_ parameter: Parameter, titled title: String? = nil, value: Binding<Double>, onEditingChanged: @escaping (Bool) -> Void = { _ in }) {
        (self.parameter, self.title, _value, self.onEditingChanged) = (parameter, title ?? parameter.title, value, onEditingChanged)
    }

    public var body: some View {
        let title = LocalizedStringResource(String.LocalizationValue(title))
        let shown = Binding(get: { parameter.shown(value) }, set: { number in value = parameter.stored(number) })
        let scale = NumericScale(in: parameter.shown(parameter.usual), step: parameter.isWhole ? 1 : nil)
        let unit = Text(verbatim: parameter.symbol)
        Group {
            switch scale.isBounded && !parameter.isSeed {
            case true: ValueSlider(title, value: shown, scale: scale, limits: parameter.shown(parameter.limits), unit: unit, onEditingChanged: onEditingChanged)
            case false:
                LabeledContent {
                    NumberField(title, value: shown, scale: scale, unit: unit, onEditingChanged: onEditingChanged)
                } label: {
                    Text(title)
                }
            }
        }.help(Text(verbatim: parameter.meaning)).accessibilityHint(Text(verbatim: parameter.meaning))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ParameterControl where Parameter == RecordParameter {
    public init?<Record: ListedRecord & BitwiseCopyable>(
        _ member: WritableKeyPath<Record, Float>, of record: Binding<Record>, titled title: String? = nil, onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        switch Record.parameter(member) {
        case let parameter?:
            let value = Binding(get: { Double(record.wrappedValue[keyPath: member]) }, set: { number in record.wrappedValue[keyPath: member] = Float(number) })
            self.init(parameter, titled: title, value: value, onEditingChanged: onEditingChanged)
        case nil: return nil
        }
    }
}
