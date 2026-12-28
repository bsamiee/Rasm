internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct NumberField: View {
    private let title: Text
    private let scale: NumericScale
    private let format: any NumericFormatStyle
    private let unit: Text?
    private let scrubbing: Axis?
    @Edited private var value: SIMD2<Double>

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @State private var draft: String?
    @State private var isRefused = false
    @State private var isOutside = false
    @FocusState private var isFocused: Bool

    public init(
        _ title: LocalizedStringResource, value: Binding<Double>, scale: NumericScale = NumericScale(), format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number, unit: Text? = nil,
        scrubbing: Axis? = .horizontal, onEditingChanged: @escaping (Bool) -> Void = { _ in }
    ) { self.init(Text(title), value: Edited(value.paired, onEditingChanged: onEditingChanged), scale: scale, format: format, unit: unit, scrubbing: scrubbing) }

    init(_ title: Text, value: Edited<SIMD2<Double>>, scale: NumericScale, format: any NumericFormatStyle, unit: Text?, scrubbing: Axis?) {
        (self.title, _value, self.scale, self.format, self.unit, self.scrubbing) = (title, value, scale, format, unit, scrubbing)
    }

    public var body: some View {
        let shown = format.text(value.x, on: scale, locale: locale)
        let limits = scale.isBounded ? [scale.range.lowerBound, scale.range.upperBound].map { format.text($0, on: scale, locale: locale) } : []
        let validation: FieldValidation = isRefused ? .invalid(Text("Enter a number.", bundle: .module)) : isOutside ? .warning(Text(verbatim: admitted)) : .valid
        HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            ZStack(alignment: .trailing) {
                ForEach(Set([shown] + limits).sorted(), id: \.self) { Text(verbatim: $0).fixedSize().hidden().accessibilityHidden(true) }
                TextField(text: Binding(get: { draft ?? shown }, set: { (draft, isRefused, isOutside) = ($0 == shown ? nil : $0, false, false) })) { title }.textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing).autocorrectionDisabled().writingToolsBehavior(.disabled).focused($isFocused).onSubmit { commit() }.onExitCommand(
                        perform: draft == nil ? nil : { cancel() }
                    ).onFieldKey([.upArrow, .downArrow]) { press in
                        commit(adding: theme.adjustment.factor(for: press.modifiers) * (press.key == .upArrow ? 1 : -1))
                        return true
                    }.accessibilityAdjustableAction { commit(adding: $0 == .increment ? 1 : -1) }
            }.monospacedDigit().fixedSize(horizontal: !limits.isEmpty, vertical: false)

            Group {
                switch scrubbing {
                case let axis?:
                    Group { unit ?? Text(Image(systemName: axis == .horizontal ? "arrow.left.and.right" : "arrow.up.and.down")) }.modifier(
                        Adjusting(session: $value, parts: [AdjustableAxis(title, on: scale, format: format, unit: unit).along(axis)], pointer: .steps(), feedback: .ends))
                case nil: unit
                }
            }.font(theme.typography.caption).foregroundStyle(.theme(isEnabled ? .secondary : .disabled)).accessibilityHidden(true)
        }.fieldFrame().fieldValidation(validation).preference(key: FieldDraftKey.self, value: validation).onChange(of: value.x.bitPattern, cancel).onChange(of: scale, cancel).onChange(of: isFocused) {
            commit()
        }
    }

    private var admitted: String {
        let ends = [scale.range.lowerBound, scale.range.upperBound].map { end in abs(end) < .greatestFiniteMagnitude ? format.text(end, on: scale, locale: locale) : nil }
        return switch (ends[0], ends[1]) {
        case (let least?, let most?): "\(least) – \(most)"
        case (let least?, nil): "≥ \(least)"
        case (nil, let most?): "≤ \(most)"
        case (nil, nil): ""
        }
    }

    private func cancel() { (draft, isRefused) = (nil, false) }

    private func commit(adding steps: Double = 0) {
        switch draft.map({ format.number(in: $0, locale: locale) }) {
        case .some(nil): isRefused = true
        case let typed:
            let base = typed.flatMap(\.self).map(scale.snap) ?? value.x
            isOutside = typed.flatMap(\.self).map { number in scale.clamp(number) != number } ?? false
            $value.set(SIMD2(steps == 0 ? base : scale.advance(base, by: steps), 0))
            cancel()
        }
    }
}
