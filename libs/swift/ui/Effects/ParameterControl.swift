internal import Foundation
public import Interface
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParameterControl: View {
    private let parameter: RecordParameter
    private let title: String?

    @Edited private var value: Double

    public init(_ parameter: RecordParameter, titled title: String? = nil, value: some EditSource<Double>) { (self.parameter, self.title, _value) = (parameter, title, Edited(value)) }

    public init(_ parameter: RecordParameter, titled title: String? = nil, value: Binding<Double>, onEditingChanged: @escaping (Bool) -> Void) {
        (self.parameter, self.title, _value) = (parameter, title, Edited(value, onEditingChanged: onEditingChanged))
    }

    public var body: some View {
        let title = LocalizedStringResource(String.LocalizationValue(title ?? parameter.title))
        let shown = $value.map(parameter.shown) { [parameter] number, _ in
            let stored = parameter.stored(number)
            return parameter.isWhole ? stored.rounded() : stored
        }
        let (usual, limits) = (parameter.shown(parameter.usual), parameter.shown(parameter.limits))
        let slides = !parameter.isSeed && usual.lowerBound.isFinite && usual.upperBound.isFinite
        let scale = NumericScale(in: slides ? usual : limits, step: parameter.shownStep)
        let unit = Text(verbatim: parameter.symbol)
        let hint = Text(verbatim: parameter.meaning)
        Group {
            if slides {
                ValueSlider(title, selection: .value(shown), scale: scale, limits: limits, unit: unit)
            } else {
                LabeledContent {
                    NumberField(title, value: shown, scale: scale, unit: unit)
                } label: {
                    Text(title)
                }
            }
        }.help(hint).accessibilityHint(hint)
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
