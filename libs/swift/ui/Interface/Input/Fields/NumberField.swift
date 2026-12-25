internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct NumberField: View {
    private let title: LocalizedStringResource
    @Binding private var value: Double
    private let scale: NumericScale
    private let format: FloatingPointFormatStyle<Double>
    private let unit: Text?
    private let scrubbing: Axis?
    private let onEditingChanged: @MainActor (Bool) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var draft: String?
    @State private var isRefused = false
    @FocusState private var isFocused: Bool

    public init(
        _ title: LocalizedStringResource, value: Binding<Double>, scale: NumericScale, format: FloatingPointFormatStyle<Double> = .number, unit: Text? = nil, scrubbing: Axis? = .horizontal,
        onEditingChanged: @escaping @MainActor (Bool) -> Void = { _ in }
    ) { (self.title, _value, self.scale, self.format, self.unit, self.scrubbing, self.onEditingChanged) = (title, value, scale, format, unit, scrubbing, onEditingChanged) }

    private var shown: String { scale.formatted(value, as: format) }

    public var body: some View {
        let validation: FieldValidation = isRefused ? .invalid(Text("Enter a number.", bundle: .module)) : .valid
        let limits = scale.boundedRange.map { [$0.lowerBound, $0.upperBound].map { scale.formatted($0, as: format) } } ?? []
        HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            ZStack(alignment: .trailing) {
                ForEach(Set([shown] + limits).sorted(), id: \.self) { Text(verbatim: $0).fixedSize().hidden().accessibilityHidden(true) }
                TextField(text: Binding(get: { draft ?? shown }, set: { (draft, isRefused) = ($0 == shown ? nil : $0, false) })) { Text(title) }.textFieldStyle(.plain).multilineTextAlignment(
                    .trailing
                ).autocorrectionDisabled().writingToolsBehavior(.disabled).focused($isFocused).onSubmit { commit() }.onExitCommand(perform: draft == nil ? nil : { cancel() }).onKeyPress(
                    keys: [.upArrow, .downArrow], phases: [.down, .repeat]
                ) { press in
                    step(by: ScrubPrecision(modifiers: press.modifiers).multiplier * (press.key == .upArrow ? 1 : -1))
                    return .handled
                }.accessibilityAdjustableAction { direction in step(by: direction == .increment ? 1 : -1) }
            }.monospacedDigit().fixedSize(horizontal: !limits.isEmpty, vertical: false)

            scrubbing.map { axis in
                Group { unit ?? Text(Image(systemName: axis == .horizontal ? "arrow.left.and.right" : "arrow.up.and.down")) }.font(theme.typography.caption).foregroundStyle(
                    .theme(isEnabled ? .secondary : .disabled)
                ).focusable(isEnabled, interactions: .edit).accessibilityElement(children: .ignore).accessibilityLabel(Text(title)).accessibilityValue(Text(verbatim: shown)).valueScrubbing(
                    $value, scale: scale, axis: axis, onEditingChanged: onEditingChanged)
            }
            (scrubbing == nil ? unit : nil)?.font(theme.typography.caption).foregroundStyle(.theme(.secondary)).accessibilityHidden(true)
        }.fieldFrame().fieldValidation(validation).preference(key: FieldDraftKey.self, value: validation).onChange(of: value, cancel).onChange(of: scale, cancel).onChange(of: isFocused) { commit() }
            .onChange(of: draft != nil) { _, editing in onEditingChanged(editing) }
    }

    private func cancel() { (draft, isRefused) = (nil, false) }

    private func commit(adding steps: Double = 0) {
        let typed = draft.map { $0.trimmingCharacters(in: .whitespaces).wholeMatch(of: format)?.output ?? .infinity }
        let base = typed?.isFinite == false ? nil : typed.map { scale.snap($0) } ?? value
        $value.commit(base.map { steps == 0 ? $0 : scale.advance($0, steps: 1, scaleMultiplier: steps) } ?? value)
        (draft, isRefused) = (base == nil ? draft : nil, base == nil)
    }

    private func step(by steps: Double) {
        onEditingChanged(true)
        commit(adding: steps)
        onEditingChanged(false)
    }
}
