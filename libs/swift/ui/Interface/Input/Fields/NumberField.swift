internal import AppKit
private import CasePathsCore
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct NumberFields<Format: ParseableFormatStyle>: View where Format.FormatOutput == String {
    private let fields: [(LocalizedStringResource, Binding<Format.FormatInput>)]
    private let format: Format

    @Environment(\.configuredTheme) private var theme

    public init(_ fields: (LocalizedStringResource, Binding<Format.FormatInput>)..., format: Format) { (self.fields, self.format) = (fields, format) }

    public var body: some View {
        let spacing = theme.field.spacing ?? theme.spacing.xs
        LayoutThatFits(in: .horizontal, HStackLayout(alignment: .firstTextBaseline, spacing: spacing), VStackLayout(alignment: .leading, spacing: spacing)) {
            ForEach(fields, id: \.0.key) { title, binding in
                LabeledContent {
                    TextField(title, value: binding, format: format).labelsHidden().textFieldStyle(.plain).multilineTextAlignment(.trailing).monospacedDigit().autocorrectionDisabled()
                        .writingToolsBehavior(.disabled).fieldFrame()
                } label: {
                    Text(title)
                }
            }
        }
    }
}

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

    private enum Exit { case submit, blur, cancel }

    private struct Lifecycle: Equatable {
        let request: Bool?
        let isAvailable: Bool
        let isFocused: Bool
        let isUsable: Bool
        let hasHold: Bool
        let canBegin: Bool
    }

    private let title: Text
    private let scale: NumericScale
    private let format: any NumericFormatStyle
    private let unit: Text?
    private let scrubbing: Axis?
    private let allowsEmpty: Bool
    private let prompt: Text?
    private var request: Binding<Bool>?
    private let showsStepper: Bool
    private let onDismiss: (() -> Void)?
    private let display: (@MainActor (Double) -> Text)?

    @Edited private var value: Double?

    @Environment(\.configuredTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @Environment(\.font) private var font
    @Environment(\.fontResolutionContext) private var fontContext

    @State private var draft: Entry?
    @State private var hold: EditSession<Double?>?
    @State private var selection: TextSelection?

    @FocusState private var isFocused: Bool

    public init(
        _ title: LocalizedStringResource, value: some EditSource<Double>, scale: NumericScale = NumericScale(), format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number,
        unit: Text? = nil, scrubbing: Axis? = .horizontal, showsStepper: Bool = false
    ) { self.init(Text(title), value: Edited(value), scale: scale, format: format, unit: unit, scrubbing: scrubbing, showsStepper: showsStepper) }

    public init(
        _ title: LocalizedStringResource, value: some EditSource<Double?>, scale: NumericScale = NumericScale(), format: some NumericFormatStyle = FloatingPointFormatStyle<Double>.number,
        unit: Text? = nil, prompt: Text? = nil, scrubbing: Axis? = .horizontal, showsStepper: Bool = false
    ) { self.init(Text(title), source: Edited(value), scale: scale, format: format, unit: unit, scrubbing: scrubbing, allowsEmpty: true, showsStepper: showsStepper, prompt: prompt) }

    init(
        _ title: Text, value: Edited<Double>, scale: NumericScale, format: any NumericFormatStyle, unit: Text?, scrubbing: Axis?, showsStepper: Bool = false,
        display: (@MainActor (Double) -> Text)? = nil, request: Binding<Bool>? = nil, onDismiss: (() -> Void)? = nil
    ) {
        self.init(
            title, source: value.part(\.entered), scale: scale, format: format, unit: unit, scrubbing: scrubbing, allowsEmpty: false, showsStepper: showsStepper, display: display, request: request,
            onDismiss: onDismiss)
    }

    private init(
        _ title: Text, source: Edited<Double?>, scale: NumericScale, format: any NumericFormatStyle, unit: Text?, scrubbing: Axis?, allowsEmpty: Bool, showsStepper: Bool, prompt: Text? = nil,
        display: (@MainActor (Double) -> Text)? = nil, request: Binding<Bool>? = nil, onDismiss: (() -> Void)? = nil
    ) {
        (self.title, _value, self.scale, self.format, self.unit, self.scrubbing) = (title, source, scale, format, unit, scrubbing)
        self.showsStepper = showsStepper
        (self.allowsEmpty, self.prompt, self.display, self.request, self.onDismiss) = (allowsEmpty, prompt, display, request, onDismiss)
    }

    public func numericEntry<ID: Hashable>(_ focus: FocusState<ID?>.Binding, equals id: ID) -> Self {
        var field = self
        field.request = focus.matching(id)
        return field
    }

    private var target: Target { Target(revision: $value.revision, value: value?.bitPattern, scale: scale, format: AnyHashable(format), locale: locale) }
    private var entry: Entry? { draft.flatMap { $0.target == target ? $0 : nil } }
    private var baseline: Double { scale.neutral ?? scale.clamp(0) }
    private var isAvailable: Bool { isEnabled && !scale.isEmpty }
    private var ownsEdit: Bool { hold?.isCurrent(for: $value) == true && hold?.isUndisturbed == true }

    public var body: some View {
        let original = target
        let label = { (number: Double) in format.text(number, on: scale, locale: locale) }
        let shown = value.map(label) ?? ""
        let current = entry
        let resting = isFocused || current?.text != nil ? nil : display.flatMap { label in value.map { label($0) } }
        let number = Text(verbatim: shown)
        let reading = resting ?? unit.map { Text("\(number) \($0)", bundle: .module) } ?? number
        let lower = scale.hasMinimum ? label(scale.range.lowerBound) : nil
        let upper = scale.hasMaximum ? label(scale.range.upperBound) : nil
        let measured = (font ?? theme.typography.body).monospacedDigit().resolve(in: fontContext).ctFont as NSFont
        let width = [lower, upper].compactMap { $0?.size(withAttributes: [.font: measured]).width }.max()
        let invalid = LocalizedStringResource("Enter a number.", bundle: .module)
        let validation: FieldValidation =
            switch current?.status {
            case .invalid?: .invalid(Text(invalid))
            case .warning?: .warning(caption(from: lower, to: upper))
            case .valid?, nil: .valid
            }
        let editing = Binding<String>(
            get: { @MainActor in entry?.text ?? shown }, set: { @MainActor input in draft = ownsEdit && original == target ? Entry(target: original, text: input == shown ? nil : input) : draft })
        let field = TextField(text: editing, selection: $selection, prompt: prompt) { title }.textFieldStyle(.plain).multilineTextAlignment(.trailing).autocorrectionDisabled().writingToolsBehavior(
            .disabled
        ).focused($isFocused).onSubmit { finish(.submit) }.onFieldKey([.upArrow, .downArrow, .escape], perform: receive).accessibilityAdjustableAction { direction in
            commit(adding: direction == .increment ? 1 : -1)
        }
        let lifecycle = Lifecycle(
            request: request?.wrappedValue, isAvailable: isAvailable, isFocused: isFocused, isUsable: isAvailable && (hold == nil || ownsEdit) && (draft == nil || current != nil),
            hasHold: hold != nil, canBegin: isAvailable && !$value.isActive)
        let tones: (value: SolvedColorScheme.Role, unit: SolvedColorScheme.Role) = isAvailable ? (.primary, .secondary) : (.disabled, .disabled)
        return HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            ZStack(alignment: .trailing) {
                field.foregroundStyle(.theme(tones.value).opacity(resting == nil ? 1 : 0)).accessibilityValue(reading, isEnabled: !isFocused && current?.text == nil && value != nil)
                resting.allowsHitTesting(false).accessibilityHidden(true)
            }.monospacedDigit().frame(minWidth: width, alignment: .trailing).fixedSize(horizontal: scale.isBounded, vertical: false)
            handle(unit: resting == nil ? unit : nil).font(theme.typography.caption).foregroundStyle(.theme(tones.unit)).accessibilityHidden(true)
            showsStepper ? Stepper(onIncrement: { commit(adding: 1) }, onDecrement: { commit(adding: -1) }) { title }.labelsHidden().disabled(!scale.canMove) : nil
        }.fieldFrame().fieldValidation(validation).preference(key: FieldDraftKey.self, value: validation).disabled(!isAvailable).onChange(of: lifecycle, initial: true) { old, new in
            switch (new.request, new.isFocused, new.hasHold) {
            case _ where !new.isUsable && old.isUsable: finish(.cancel)
            case (_, false, true), (false?, true, _): finish(.blur)
            case (_, false, false) where old.isFocused, (true?, _, _) where !new.isAvailable: request?.wrappedValue = false
            case (true?, false, false):
                let text = entry?.text ?? shown
                (isFocused, selection) = (true, TextSelection(range: text.startIndex..<text.endIndex))
            case (_, true, false) where new.canBegin: begin()
            default: return
            }
        }.onChange(of: isFocused && validation.isInvalid) { _, refused in
            let announcement = refused ? AccessibilityNotification.Announcement(invalid.resolved(in: locale)) : nil
            announcement?.post()
        }.onDisappear { finish(.cancel) }
    }

    @ContentBuilder private func handle(unit: Text?) -> some View {
        switch scrubbing {
        case let axis?:
            Group { unit ?? Text(Image(systemName: theme.symbols.adjustment(along: axis))) }.modifier(
                Adjusting(
                    session: $value.map({ ($0 ?? baseline).paired }, { next, _ in next.x }), parts: [AdjustableAxis(title, on: scale, format: format, unit: unit).along(axis)], pointer: .steps(),
                    feedback: theme.slider.feedback))
        case nil: unit
        }
    }

    private func caption(from lower: String?, to upper: String?) -> Text? {
        switch (lower, upper) {
        case (let low?, let high?): Text("\(low) – \(high)", bundle: .module)
        case (let low?, nil): Text("≥ \(low)", bundle: .module)
        case (nil, let high?): Text("≤ \(high)", bundle: .module)
        case (nil, nil): nil
        }
    }

    private func receive(_ press: KeyPress) -> Bool {
        switch (press.key, theme.adjustment.response(for: press)) {
        case (.upArrow, let response?): return commit(adding: response.factor, bypassingAttraction: response.bypassesAttraction)
        case (.downArrow, let response?): return commit(adding: -response.factor, bypassingAttraction: response.bypassesAttraction)
        case (.escape, _) where press.heldModifiers.isEmpty:
            finish(.cancel)
            onDismiss?()
            return true
        default: return false
        }
    }

    private func begin() {
        let current = entry
        switch $value.claim() {
        case let session?:
            (hold, draft) = (session, Entry(target: target, text: current?.text, status: current?.status ?? .valid))
            request?.wrappedValue = true
        case nil: finish(.cancel)
        }
    }

    private func finish(_ exit: Exit) {
        let current = entry
        let composing = NSTextInputContext.isComposing
        let cancelled = exit == .cancel || !ownsEdit || current == nil || composing
        let accepted = !cancelled && (current?.text == nil || commit(adding: 0))
        switch exit {
        case .submit where composing || !cancelled && !accepted: return
        case .blur, .cancel, .submit:
            let pending = cancelled ? nil : entry
            let proposed = value
            let committed = hold.take()?.end(reverting: !accepted) == true
            let changed = accepted && !Edit.matches(proposed, value)
            let refused = accepted && !committed
            draft =
                switch (refused, changed, pending) {
                case (true, _, _): Entry(target: target, text: current?.text, status: .invalid)
                case (false, true, _): Entry(target: target, status: .warning)
                case (false, false, let pending?) where pending.status != .valid: Entry(target: target, text: pending.text, status: pending.status)
                case (false, false, _): nil
                }
            let retry = refused && exit == .submit
            (isFocused, selection) = (retry, retry ? selection : nil)
            request?.wrappedValue = retry
            switch (exit, committed, refused) {
            case (.submit, false, true): begin()
            case (.submit, true, _): onDismiss?()
            default: return
            }
        }
    }

    @discardableResult private func commit(adding steps: Double, bypassingAttraction bypass: Bool = false) -> Bool {
        let current = entry
        let writer: EditSession<Double?>? =
            switch hold {
            case _ where !isAvailable || NSTextInputContext.isComposing || current?.status == .invalid: nil
            case let claim? where ownsEdit && current != nil: claim
            case nil where !isFocused && !$value.isActive: $value
            case .some, nil: nil
            }
        let text = writer == nil ? nil : current?.text
        let clears = allowsEmpty && steps == 0 && text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true
        let typed = clears ? nil : text.flatMap { format.number(in: $0, locale: locale) }
        let base = text == nil ? writer.map { $0.value ?? baseline } : typed.map { scale.snap($0, bypassingAttraction: true) }
        let next = base.flatMap { number in scale.neighbor(of: number, by: steps, bypassingAttraction: bypass) ?? (text == nil ? nil : number) }
        switch (writer, clears, next) {
        case (let session?, true, _), (let session?, false, .some):
            let before = value
            session.set(next)
            let accepted = value
            let refused = !Edit.matches(next, accepted) && Edit.matches(before, accepted)
            let limited = typed.map { scale.clamp($0) != $0 } == true
            draft =
                switch (refused, text) {
                case (true, let text?): Entry(target: target, text: text, status: .invalid)
                case (false, .some) where limited || !Edit.matches(next, accepted): Entry(target: target, status: .warning)
                case (_, nil), (false, .some): hold.map { _ in Entry(target: target) }
                }
            return !refused
        case (.some, false, nil) where text != nil:
            draft?.status = .invalid
            return false
        case (nil, _, _), (.some, false, nil): return false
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
