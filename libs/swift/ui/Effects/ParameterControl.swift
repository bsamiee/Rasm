internal import Foundation
public import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParameterControl: View {
    private let parameter: RecordParameter
    private let title: String

    @Edited private var value: Double

    public init(_ parameter: RecordParameter, titled title: String? = nil, value: some EditSource<Double>) {
        (self.parameter, self.title, _value) = (parameter, title ?? parameter.title, Edited(value))
    }

    public init(_ parameter: RecordParameter, titled title: String? = nil, value: Binding<Double>, onEditingChanged: @escaping (Bool) -> Void) {
        (self.parameter, self.title, _value) = (parameter, title ?? parameter.title, Edited(value, onEditingChanged: onEditingChanged))
    }

    public var body: some View {
        let title = LocalizedStringResource(String.LocalizationValue(title))
        let step = parameter.shownStep
        let shown = $value.map(parameter.shown) { number, _ in
            let stored = parameter.stored(number)
            return parameter.isWhole ? stored.rounded() : stored
        }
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
    public init?<Record: ListedRecord, Scalar: BinaryFloatingPoint>(
        _ member: WritableKeyPath<Record, Scalar>, of record: Binding<Record>, titled title: String? = nil, onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) { self.init(Record.parameter(member), titled: title, binding: record[dynamicMember: member].real, onEditingChanged: onEditingChanged) }

    public init?<Record: ListedRecord, Scalar: FixedWidthInteger>(
        _ member: WritableKeyPath<Record, Scalar>, of record: Binding<Record>, titled title: String? = nil, onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) {
        let precision = Double.significandBitCount + 1
        let exact = Int128(1) << precision
        let field = Record.parameter(member).flatMap { parameter in
            let representable = parameter.integerLimits.map { limits in limits.lowerBound >= -exact && limits.upperBound <= exact }
            return Scalar.bitWidth <= precision || representable == true ? parameter : nil
        }
        self.init(field, titled: title, binding: record[dynamicMember: member].real, onEditingChanged: onEditingChanged)
    }

    private init?(_ parameter: RecordParameter?, titled title: String?, binding: Binding<Double>, onEditingChanged: @escaping (Bool) -> Void) {
        switch parameter {
        case let parameter?: self.init(parameter, titled: title, value: binding, onEditingChanged: onEditingChanged)
        case nil: return nil
        }
    }
}
