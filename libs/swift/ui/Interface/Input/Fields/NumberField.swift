internal import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct NumberField: View {
    private struct Target: Equatable {
        let revision: UUID?
        let value: UInt64
        let scale: NumericScale
    }

    private struct Entry {
        let target: Target
        var text: String?
        var status = ValidationStatus.valid
    }

    private let title: Text
    private let scale: NumericScale
    private let format: any NumericFormatStyle
    private let unit: Text?
    private let scrubbing: Axis?
    private let request: UUID?
    private let onDismiss: (() -> Void)?
    @Edited private var value: SIMD2<Double>

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @State private var held: Entry?
    @State private var selection: TextSelection?
    @FocusState private var isFocused: Bool

    public init(
        _ title: LocalizedStringResource, value: some EditSource<Double>, scale: NumericScale = NumericScale(), format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number,
        unit: Text? = nil, scrubbing: Axis? = .horizontal
    ) { self.init(Text(title), value: Edited(value).part(\.paired), scale: scale, format: format, unit: unit, scrubbing: scrubbing) }

    init(_ title: Text, value: Edited<SIMD2<Double>>, scale: NumericScale, format: any NumericFormatStyle, unit: Text?, scrubbing: Axis?, request: UUID? = nil, onDismiss: (() -> Void)? = nil) {
        (self.title, _value, self.scale, self.format, self.unit, self.scrubbing) = (title, value, scale, format, unit, scrubbing)
        (self.request, self.onDismiss) = (request, onDismiss)
    }

    private var target: Target { Target(revision: $value.revision, value: value.x.bitPattern, scale: scale) }
    private var entry: Entry? { held.flatMap { $0.target == target ? $0 : nil } }
    private var isAvailable: Bool { isEnabled && !scale.isEmpty }
    private var isEditable: Bool { isAvailable && !$value.isActive }

    public var body: some View {
        let original = target
        let shown = format.text(value.x, on: scale, locale: locale)
        let text = entry?.text ?? shown
        let limits = [(scale.hasMinimum, scale.range.lowerBound), (scale.hasMaximum, scale.range.upperBound)].map { isStated, end in isStated ? format.text(end, on: scale, locale: locale) : nil }
        let validation: FieldValidation =
            switch entry?.status {
            case .invalid?: .invalid(Text("Enter a number.", bundle: .module))
            case .warning?: .warning(caption(of: limits))
            case .valid?, nil: .valid
            }
        let editing = Binding<String>(get: { @MainActor in entry?.text ?? shown }, set: { @MainActor input in held = isEditable && original == target ? Entry(target: original, text: input) : nil })
        let field = TextField(text: editing, selection: $selection) { title }.textFieldStyle(.plain).multilineTextAlignment(.trailing).autocorrectionDisabled().writingToolsBehavior(.disabled).focused(
            $isFocused
        ).onSubmit(submit).onFieldKey([.upArrow, .downArrow, .escape], perform: receive).accessibilityAdjustableAction { direction in commit(adding: direction == .increment ? 1 : -1) }
        return HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            ZStack(alignment: .trailing) {
                ForEach(Set(limits.compactMap(\.self) + [text]).sorted(), id: \.self) { Text(verbatim: $0).fixedSize().hidden().accessibilityHidden(true) }
                field
            }.monospacedDigit().fixedSize(horizontal: scale.isBounded, vertical: false)

            handle.font(theme.typography.caption).foregroundStyle(.theme(isEnabled ? .secondary : .disabled)).accessibilityHidden(true)
        }.fieldFrame().fieldValidation(validation).preference(key: FieldDraftKey.self, value: validation).disabled(!isAvailable).onChange(of: request, initial: true) { _, request in
            let isEntering = request != nil && isEditable
            (isFocused, selection) = isEntering ? (true, TextSelection(range: text.startIndex..<text.endIndex)) : (isFocused, selection)
        }.onChange(of: original) { _, latest in
            let isReplaced = held?.text != nil && held?.target != latest
            (isReplaced ? cancel : nil)?()
        }.onChange(of: isAvailable) { _, isAllowed in (isAllowed ? nil : cancel)?() }.onChange(of: isFocused) { _, isFocused in (isFocused ? nil : submit)?() }
    }

    @ContentBuilder private var handle: some View {
        if let axis = scrubbing {
            Group { unit ?? Text(Image(systemName: axis == .horizontal ? "arrow.left.and.right" : "arrow.up.and.down")) }.modifier(
                Adjusting(session: $value, parts: [AdjustableAxis(title, on: scale, format: format, unit: unit).along(axis)], pointer: .steps(), feedback: .ends))
        } else {
            unit
        }
    }

    private func caption(of limits: [String?]) -> Text? {
        switch (limits[0], limits[1]) {
        case (let low?, let high?): Text(verbatim: "\(low) – \(high)")
        case (let low?, nil): Text(verbatim: "≥ \(low)")
        case (nil, let high?): Text(verbatim: "≤ \(high)")
        case (nil, nil): nil
        }
    }

    // --- [ENTRY]

    private func receive(_ press: KeyPress) -> Bool {
        let steps = theme.adjustment.factor(for: press.modifiers)
        switch press.key {
        case _ where !press.modifiers.isDisjoint(with: [.command, .control]): return false
        case .upArrow: return commit(adding: steps)
        case .downArrow: return commit(adding: -steps)
        case _ where entry?.text == nil && request == nil: return false
        default:
            cancel()
            return true
        }
    }

    private func cancel() {
        (held, selection) = (nil, nil)
        onDismiss?()
    }

    private func submit() {
        let isSettled = entry?.text == nil || commit(adding: 0)
        (isSettled ? onDismiss : nil)?()
    }

    @discardableResult private func commit(adding steps: Double) -> Bool {
        let (current, isOpen) = (entry, isEditable && !NSTextInputContext.isComposing && entry?.status != .invalid)
        let typed = current?.text.flatMap { format.number(in: $0, locale: locale) }
        let base = typed.map(scale.snap)
        let next = current?.text == nil ? scale.neighbor(of: value.x, by: steps) : base.map { scale.neighbor(of: $0, by: steps) ?? $0 }
        switch next {
        case let next? where isOpen:
            held = nil
            $value.set(SIMD2(next, 0))
            let isLimited = typed.map { !Edit.matches(value.x, next) || scale.clamp($0) != $0 } == true
            held = isLimited ? Entry(target: target, status: .warning) : nil
            return true
        case nil where isOpen && current?.text != nil:
            held?.status = .invalid
            return false
        default: return false
        }
    }
}
