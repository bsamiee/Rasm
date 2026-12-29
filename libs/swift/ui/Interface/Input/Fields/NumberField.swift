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
    @State private var status = ValidationStatus.valid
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
        func limit(_ end: Double) -> String? { abs(end) < .greatestFiniteMagnitude ? format.text(end, on: scale, locale: locale) : nil }
        let (lower, upper) = (limit(scale.range.lowerBound), limit(scale.range.upperBound))
        let validation: FieldValidation =
            switch (status, lower, upper) {
            case (.invalid, _, _): .invalid(Text("Enter a number.", bundle: .module))
            case (.warning, let low?, let high?): .warning(Text(verbatim: "\(low) – \(high)"))
            case (.warning, let low?, nil): .warning(Text(verbatim: "≥ \(low)"))
            case (.warning, nil, let high?): .warning(Text(verbatim: "≤ \(high)"))
            case (.warning, nil, nil), (.valid, _, _): .valid
            }
        let samples = scale.isBounded ? [shown, lower, upper].compactMap(\.self) : [shown]
        return HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            ZStack(alignment: .trailing) {
                ForEach(Set(samples).sorted(), id: \.self) { Text(verbatim: $0).fixedSize().hidden().accessibilityHidden(true) }
                TextField(text: Binding(get: { draft ?? shown }, set: { (draft, status) = ($0 == shown ? nil : $0, .valid) })) { title }.textFieldStyle(.plain).multilineTextAlignment(.trailing)
                    .autocorrectionDisabled().writingToolsBehavior(.disabled).focused($isFocused).onSubmit { commit() }.onExitCommand(perform: draft == nil ? nil : { cancel() }).onFieldKey([
                        .upArrow, .downArrow
                    ]) { press in
                        commit(adding: theme.adjustment.factor(for: press.modifiers) * (press.key == .upArrow ? 1 : -1))
                        return true
                    }.accessibilityAdjustableAction { commit(adding: $0 == .increment ? 1 : -1) }
            }.monospacedDigit().fixedSize(horizontal: scale.isBounded, vertical: false)

            Group {
                switch scrubbing {
                case let axis?:
                    Group { unit ?? Text(Image(systemName: axis == .horizontal ? "arrow.left.and.right" : "arrow.up.and.down")) }.modifier(
                        Adjusting(session: $value, parts: [AdjustableAxis(title, on: scale, format: format, unit: unit).along(axis)], pointer: .steps(), feedback: .ends))
                case nil: unit
                }
            }.font(theme.typography.caption).foregroundStyle(.theme(isEnabled ? .secondary : .disabled)).accessibilityHidden(true)
        }.fieldFrame().fieldValidation(validation).preference(key: FieldDraftKey.self, value: validation).onChange(of: value.x.bitPattern) { status = draft.take() == nil ? status : .valid }.onChange(
            of: scale, cancel
        ).onChange(of: isFocused) { commit() }
    }

    private func cancel() { (draft, status) = (nil, .valid) }

    private func commit(adding steps: Double = 0) {
        switch (draft, draft.flatMap { format.number(in: $0, locale: locale) }) {
        case (.some, nil): status = .invalid
        case (_, let typed):
            let base = typed.map(scale.snap) ?? value.x
            status = typed.map { scale.clamp($0) != $0 } == true ? .warning : .valid
            draft = nil
            $value.set(SIMD2(steps == 0 ? base : scale.advance(base, by: steps), 0))
        }
    }
}
