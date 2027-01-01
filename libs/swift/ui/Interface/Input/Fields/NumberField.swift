internal import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct NumberField: View {
    private struct Target: Equatable {
        let revision: UUID?
        let value: UInt64?
        let scale: NumericScale
        let format: AnyHashable
        let locale: Locale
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
    private let allowsEmpty: Bool
    private let prompt: Text?
    private let request: UUID?
    private let onDismiss: (() -> Void)?

    @Edited private var value: Double?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @Environment(\.font) private var font
    @Environment(\.fontResolutionContext) private var fontContext

    @State private var held: Entry?
    @State private var selection: TextSelection?

    @FocusState private var isFocused: Bool

    public init(
        _ title: LocalizedStringResource, value: some EditSource<Double>, scale: NumericScale = NumericScale(), format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number,
        unit: Text? = nil, scrubbing: Axis? = .horizontal
    ) { self.init(Text(title), value: Edited(value), scale: scale, format: format, unit: unit, scrubbing: scrubbing) }

    public init(
        _ title: LocalizedStringResource, value: some EditSource<Double?>, scale: NumericScale = NumericScale(), format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number,
        unit: Text? = nil, prompt: Text? = nil, scrubbing: Axis? = .horizontal
    ) { self.init(Text(title), source: Edited(value), scale: scale, format: format, unit: unit, scrubbing: scrubbing, allowsEmpty: true, prompt: prompt) }

    init(_ title: Text, value: Edited<Double>, scale: NumericScale, format: any NumericFormatStyle, unit: Text?, scrubbing: Axis?, request: UUID? = nil, onDismiss: (() -> Void)? = nil) {
        self.init(title, source: value.part(\.entered), scale: scale, format: format, unit: unit, scrubbing: scrubbing, allowsEmpty: false, request: request, onDismiss: onDismiss)
    }

    private init(
        _ title: Text, source: Edited<Double?>, scale: NumericScale, format: any NumericFormatStyle, unit: Text?, scrubbing: Axis?, allowsEmpty: Bool, prompt: Text? = nil, request: UUID? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        (self.title, _value, self.scale, self.format, self.unit, self.scrubbing) = (title, source, scale, format, unit, scrubbing)
        (self.allowsEmpty, self.prompt, self.request, self.onDismiss) = (allowsEmpty, prompt, request, onDismiss)
    }

    private var target: Target { Target(revision: $value.revision, value: value?.bitPattern, scale: scale, format: AnyHashable(format), locale: locale) }
    private var entry: Entry? { held.flatMap { $0.target == target ? $0 : nil } }
    private var baseline: Double { scale.neutral ?? scale.clamp(0) }
    private var isAvailable: Bool { isEnabled && !scale.isEmpty }
    private var isEditable: Bool { isAvailable && !$value.isActive }

    public var body: some View {
        let original = target
        let label = { (number: Double) in format.text(number, on: scale, locale: locale) }
        let shown = value.map(label) ?? ""
        let draft = entry
        let text = draft?.text ?? shown
        let lower = scale.hasMinimum ? label(scale.range.lowerBound) : nil
        let upper = scale.hasMaximum ? label(scale.range.upperBound) : nil
        let measured = (font ?? theme.typography.body).monospacedDigit().resolve(in: fontContext).ctFont as NSFont
        let width = [lower, upper].compactMap { $0?.size(withAttributes: [.font: measured]).width }.max()
        let validation: FieldValidation =
            switch draft?.status {
            case .invalid?: .invalid(Text("Enter a number.", bundle: .module))
            case .warning?: .warning(caption(from: lower, to: upper))
            case .valid?, nil: .valid
            }
        let editing = Binding<String>(
            get: { @MainActor in entry?.text ?? shown },
            set: { @MainActor input in
                let changed = input != shown || value.map(scale.range.contains) == false
                held = isEditable && original == target ? (changed ? Entry(target: original, text: input) : nil) : held
            })
        let field = TextField(text: editing, selection: $selection, prompt: prompt) { title }.textFieldStyle(.plain).multilineTextAlignment(.trailing).autocorrectionDisabled().writingToolsBehavior(
            .disabled
        ).focused($isFocused).onSubmit(submit).onFieldKey([.upArrow, .downArrow, .escape], perform: receive).accessibilityAdjustableAction { direction in
            commit(adding: direction == .increment ? 1 : -1)
        }
        return HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            field.monospacedDigit().frame(minWidth: width, alignment: .trailing).fixedSize(horizontal: scale.isBounded, vertical: false)
            handle.font(theme.typography.caption).foregroundStyle(.theme(isEnabled ? .secondary : .disabled)).accessibilityHidden(true)
        }.fieldFrame().fieldValidation(validation).preference(key: FieldDraftKey.self, value: validation).disabled(!isAvailable).onChange(of: request, initial: true) { _, request in
            let isEntering = request != nil && isEditable
            (isFocused, selection) = isEntering ? (true, TextSelection(range: text.startIndex..<text.endIndex)) : (isFocused, selection)
        }.onChange(of: original) { (held != nil && entry == nil ? cancel : nil)?() }.onChange(of: isAvailable) { _, isAllowed in (isAllowed ? nil : cancel)?() }.onChange(of: isFocused) {
            _, isFocused in (isFocused ? nil : submit)?()
        }
    }

    @ContentBuilder private var handle: some View {
        switch scrubbing {
        case let axis?:
            Group { unit ?? Text(Image(systemName: axis == .horizontal ? "arrow.left.and.right" : "arrow.up.and.down")) }.modifier(
                Adjusting(
                    session: $value.map({ ($0 ?? baseline).paired }, { next, _ in next.x }), parts: [AdjustableAxis(title, on: scale, format: format, unit: unit).along(axis)], pointer: .steps(),
                    feedback: theme.slider.feedback))
        case nil: unit
        }
    }

    private func caption(from lower: String?, to upper: String?) -> Text? {
        switch (lower, upper) {
        case (let low?, let high?): Text(verbatim: "\(low) – \(high)")
        case (let low?, nil): Text(verbatim: "≥ \(low)")
        case (nil, let high?): Text(verbatim: "≤ \(high)")
        case (nil, nil): nil
        }
    }

    private func receive(_ press: KeyPress) -> Bool {
        let steps = theme.adjustment.response(to: press.modifiers).factor
        switch press.key {
        case _ where !press.modifiers.isDisjoint(with: [.command, .control]): return false
        case .upArrow: return commit(adding: steps)
        case .downArrow: return commit(adding: -steps)
        case _ where entry == nil && request == nil: return false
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
        let current = entry
        let isOpen = isEditable && !NSTextInputContext.isComposing && current?.status != .invalid
        let draft = isOpen ? current?.text : nil
        let clears = allowsEmpty && steps == 0 && draft?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
        let typed = clears ? nil : draft.flatMap { format.number(in: $0, locale: locale) }
        let base = draft == nil ? value ?? baseline : typed.map(scale.snap)
        let next = base.flatMap { number in scale.neighbor(of: number, by: steps) ?? (draft == nil ? nil : number) }
        switch (isOpen, clears, next) {
        case (true, true, _), (true, false, .some):
            let before = value
            held = nil
            $value.set(next)
            let accepted = value
            let refused = !Edit.matches(next, accepted) && Edit.matches(before, accepted)
            let limited = typed.map { scale.clamp($0) != $0 } == true
            held =
                switch (refused, draft) {
                case (true, let text?): Entry(target: target, text: text, status: .invalid)
                case (false, .some) where limited || !Edit.matches(next, accepted): Entry(target: target, status: .warning)
                default: nil
                }
            return !refused
        case (true, false, nil) where draft != nil:
            held?.status = .invalid
            return false
        default: return false
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Double {
    fileprivate var entered: Double? {
        get { self }
        set { self = newValue ?? self }
    }
}
