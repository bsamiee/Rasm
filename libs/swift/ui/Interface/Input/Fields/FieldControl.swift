internal import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldMode: ~Sendable {
    case plain(Binding<String>, prompt: Text? = nil, axis: Axis = .horizontal)
    case multiline(Binding<String>, prompt: Text? = nil, lineLimit: ClosedRange<Int> = 3...8)
    case secure(Binding<String>, prompt: Text? = nil, reveal: SecretReveal = .untilResigned, copyTTL: Duration? = .seconds(30))
    case search(Binding<String>, prompt: Text? = nil, showsClearButton: Bool = true, onSubmit: @MainActor () -> Void = {})
    case numeric(
        Binding<Double>, scale: NumericScale, format: FloatingPointFormatStyle<Double> = .number, unit: Text? = nil, scrubbing: Axis? = .horizontal,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil)
    case code(Binding<String>, format: OneTimeCodeFormat = OneTimeCodeFormat(), presentation: OneTimeCodePresentation = .inline, onComplete: @MainActor (String) -> Void = { _ in })
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FieldControlMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var contentSpacing: CGFloat?
    public var segmentedCellSpacing: CGFloat?
    public var segmentedCellVerticalPadding: CGFloat?

    public init(contentSpacing: CGFloat? = nil, segmentedCellSpacing: CGFloat? = nil, segmentedCellVerticalPadding: CGFloat? = nil) {
        self.contentSpacing = contentSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.segmentedCellSpacing = segmentedCellSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.segmentedCellVerticalPadding = segmentedCellVerticalPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var fieldControlMetrics = FieldControlMetrics.standard
    @Entry var fieldCompositionBinding: Binding<Bool>?
    @Entry var fieldCommandInterceptor: NativeFieldCommands?
}

extension View {
    public func fieldControlMetrics(_ metrics: FieldControlMetrics) -> some View { environment(\.fieldControlMetrics, metrics) }

    func fieldComposing(_ binding: Binding<Bool>) -> some View { environment(\.fieldCompositionBinding, binding) }

    func fieldCommands(_ commands: NativeFieldCommands) -> some View { environment(\.fieldCommandInterceptor, commands) }
}

extension Binding where Value: Equatable {
    @MainActor func trackingEdits(_ field: FormFieldEvents?) -> Self {
        field.map { field in
            Self(
                get: { wrappedValue },
                set: { proposed, transaction in
                    let target = self.transaction(transaction)
                    let previous = target.wrappedValue
                    target.wrappedValue = proposed
                    (target.wrappedValue == previous ? nil : field)?.record(.change)
                })
        } ?? self
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FieldControl<Leading: View, Trailing: View>: View {
    private let titleResource: LocalizedStringResource
    private let mode: FieldMode
    private let validation: FieldValidation?
    private let chrome: FieldChrome?
    private let externalFocus: Binding<Bool>?
    private let initiallyFocused: Bool
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.fieldControlMetrics) private var metrics
    @Environment(\.formFieldEvents) private var formFieldEvents
    @Environment(\.fieldCompositionBinding) private var externalComposition
    @Environment(\.fieldCommandInterceptor) private var commandInterceptor
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var multilineFocus: Bool
    @State private var nativeFocus = false
    @State private var isComposing = false
    @State private var numericValidation: FieldValidation = .valid
    @State private var focusID = UUID()

    private var usesMultilineSwiftUI: Bool {
        switch mode {
        case .multiline: true
        case .plain(_, _, .vertical): true
        case .plain(_, _, .horizontal), .secure, .search, .numeric, .code: false
        }
    }

    private var isFieldFocused: Bool { usesMultilineSwiftUI ? multilineFocus : nativeFocus }

    private var bodyFont: NSFont { theme.typography.body.resolve(in: fontContext).ctFont as NSFont }

    public init(
        _ title: LocalizedStringResource, mode: FieldMode, validation: FieldValidation? = nil, chrome: FieldChrome? = nil, focus: Binding<Bool>? = nil, initiallyFocused: Bool = false,
        @ContentBuilder leading: () -> Leading = { EmptyView() }, @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        titleResource = title
        self.mode = mode
        self.validation = validation
        self.chrome = chrome
        externalFocus = focus
        self.initiallyFocused = initiallyFocused
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        let label = titleResource.resolved(in: locale)
        let title = Text(titleResource)
        let ink = NSColor(cgColor: theme.colors.resolved(for: colorScheme, contrast: contrast)[isEnabled ? .primary : .disabled].cgColor) ?? (isEnabled ? .labelColor : .disabledControlTextColor)
        let composition = Binding(
            get: { isComposing },
            set: { active in
                isComposing = active
                externalComposition?.wrappedValue = active
            })
        return HStack(spacing: metrics.contentSpacing ?? theme.spacing.xs) {
            leading
            switch mode {
            case .plain(let text, let prompt, .horizontal):
                let tracked = text.trackingEdits(formFieldEvents)
                NativeSingleLineField(
                    text: tracked, accessibilityLabel: label, font: bodyFont, textColor: ink, isEnabled: isEnabled, initiallyFocused: initiallyFocused, isFocused: $nativeFocus,
                    isComposing: composition,
                    commands: NativeFieldCommands(
                        onSubmit: { isShifted in
                            switch commandInterceptor?.onSubmit?(isShifted) {
                            case true?: return true
                            default:
                                formFieldEvents?.record(.submit)
                                return true
                            }
                        }, onCancel: commandInterceptor?.onCancel, onMove: commandInterceptor?.onMove, onDeleteWhenEmpty: commandInterceptor?.onDeleteWhenEmpty)
                ).overlay(alignment: .leading) {
                    (tracked.wrappedValue.isEmpty && !isComposing ? prompt : nil).map { prompt in
                        prompt.font(theme.typography.body).foregroundStyle(theme.colors.secondary).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            case .plain(let text, let prompt, .vertical), .multiline(let text, let prompt, _):
                let field = TextField(text: text.trackingEdits(formFieldEvents), prompt: prompt, axis: .vertical) { title }.textFieldStyle(.plain).focusEffectDisabled().focused($multilineFocus)
                switch mode {
                case .multiline(_, _, let limit): field.lineLimit(limit)
                default: field
                }
            case .secure(let text, let prompt, let reveal, let copyTTL):
                SecureEntry(
                    title: label, text: text.trackingEdits(formFieldEvents), prompt: prompt, reveal: reveal, copyTTL: copyTTL, initiallyFocused: initiallyFocused, isFocused: $nativeFocus,
                    isComposing: composition, font: bodyFont, textColor: ink
                ) { formFieldEvents?.record(.submit) }
            case .search(let text, let prompt, let showsClearButton, let onSubmit):
                SearchEntry(
                    title: label, text: text.trackingEdits(formFieldEvents), prompt: prompt, showsClearButton: showsClearButton, initiallyFocused: initiallyFocused, isFocused: $nativeFocus,
                    isComposing: composition, font: bodyFont, textColor: ink, onSubmit: onSubmit)
            case .numeric(let value, let scale, let format, let unit, let scrubbing, let onEditingChanged):
                let draftValidation = Binding(
                    get: { numericValidation },
                    set: { validation in
                        numericValidation = validation
                        formFieldEvents?.validateDraft(focusID, validation)
                    })
                NumericEntry(
                    title: title, accessibilityTitle: label, value: value, validation: draftValidation, scale: scale, format: format, unit: unit, scrubbing: scrubbing,
                    initiallyFocused: initiallyFocused, isFocused: $nativeFocus, isComposing: composition, font: bodyFont, textColor: ink, onEditingChanged: onEditingChanged)
            case .code(let text, let format, let presentation, let onComplete):
                CodeEntry(
                    accessibilityTitle: label, text: text, format: format, presentation: presentation, initiallyFocused: initiallyFocused, isFocused: $nativeFocus, isComposing: composition,
                    onComplete: onComplete
                ) { formFieldEvents?.record(.submit) }
            }
            trailing
        }.onChange(of: isFieldFocused) { previous, current in
            (previous && !current ? formFieldEvents : nil)?.record(.blur)
            (externalFocus?.wrappedValue != current ? externalFocus : nil)?.wrappedValue = current
        }.onChange(of: externalFocus?.wrappedValue, initial: true) { _, requested in
            switch (requested, isFieldFocused, isEnabled) {
            case (true?, false, true): setFocus(true)
            case (false?, true, _): setFocus(false)
            default: ()
            }
        }.onChange(of: formFieldEvents, initial: true) { previous, current in
            (previous == current ? nil : previous)?.detachFocus(focusID)
            current?.attachFocus(focusID) { setFocus(true) }
        }.onDisappear {
            formFieldEvents?.detachFocus(focusID)
            externalFocus?.wrappedValue = false
            externalComposition?.wrappedValue = false
        }.defaultFocus($multilineFocus, usesMultilineSwiftUI && initiallyFocused && isEnabled).onSubmit { (usesMultilineSwiftUI ? formFieldEvents : nil)?.record(.submit) }.modifier(
            FieldChromeModifier(validation: numericValidation == .valid ? validation : (validation ?? .valid).merging(with: numericValidation), chrome: chrome, isFocused: isFieldFocused))
    }

    private func setFocus(_ focused: Bool) {
        let multiline = usesMultilineSwiftUI
        (multiline && multilineFocus != focused ? $multilineFocus : nil)?.wrappedValue = focused
        (multiline ? nil : $nativeFocus)?.commit(focused)
    }
}

private struct SearchEntry: View {
    let title: String
    @Binding var text: String
    let prompt: Text?
    let showsClearButton: Bool
    let initiallyFocused: Bool
    @Binding var isFocused: Bool
    let isComposing: Binding<Bool>
    let font: NSFont
    let textColor: NSColor
    let onSubmit: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.fieldControlMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.formFieldEvents) private var formFieldEvents
    @Environment(\.fieldCommandInterceptor) private var commandInterceptor

    var body: some View {
        HStack(spacing: metrics.contentSpacing ?? theme.spacing.xs) {
            Image(systemName: "magnifyingglass").font(theme.typography.callout).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            NativeSingleLineField(
                text: $text, accessibilityLabel: title, accessibilitySubrole: .searchField, font: font, textColor: textColor, isEnabled: isEnabled, initiallyFocused: initiallyFocused,
                isFocused: $isFocused, isComposing: isComposing,
                commands: NativeFieldCommands(
                    onSubmit: { isShifted in
                        switch isEnabled && (formFieldEvents?.submit() ?? true) {
                        case true:
                            (commandInterceptor?.onSubmit?(isShifted) == true ? nil : onSubmit)?()
                            return true
                        case false: return false
                        }
                    },
                    onCancel: {
                        switch (isEnabled, text.isEmpty) {
                        case (true, false):
                            text = ""
                            return true
                        default: return commandInterceptor?.onCancel?() ?? false
                        }
                    }, onMove: commandInterceptor?.onMove, onDeleteWhenEmpty: commandInterceptor?.onDeleteWhenEmpty)
            ).overlay(alignment: .leading) {
                (text.isEmpty && !isComposing.wrappedValue ? (prompt ?? Text(.search)) : nil).map { placeholder in
                    placeholder.font(theme.typography.body).foregroundStyle(theme.colors.secondary).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            (showsClearButton && !text.isEmpty ? LocalizedStringResource("Clear search", bundle: .module) : nil).map { label in
                FieldClearButton(label: label) {
                    text = ""
                    isFocused = true
                }
            }
        }.motionAnimation(.micro, value: text.isEmpty)
    }
}

private struct NumericEntry: View {
    // --- [STATE]

    let title: Text
    let accessibilityTitle: String
    @Binding var value: Double
    @Binding var validation: FieldValidation
    let scale: NumericScale
    let format: FloatingPointFormatStyle<Double>
    let unit: Text?
    let scrubbing: Axis?
    let initiallyFocused: Bool
    @Binding var isFocused: Bool
    let isComposing: Binding<Bool>
    let font: NSFont
    let textColor: NSColor
    let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.formFieldEvents) private var events
    @State private var draft: (text: String, expected: UInt64)?
    @State private var isEditing = false
    @FocusState private var isScrubFocused: Bool

    private var displayedValue: String { scale.formatted(value, as: format) }

    // --- [BODY]

    var body: some View {
        let text = Binding(
            get: { draft?.text ?? displayedValue },
            set: { typed in
                switch typed == draft?.text ? nil : typed {
                case let next?:
                    draft = (next, draft?.expected ?? value.bitPattern)
                    validation = .valid
                    editingChanged(true)
                    events?.record(.change)
                case nil: ()
                }
            })
        let templates = (scale.hasBoundedDomain ? scale.boundedRange : nil).map { limits in [limits.lowerBound, limits.upperBound].map { scale.formatted($0, as: format) } } ?? []
        ZStack(alignment: .trailing) {
            ForEach(Array(Set(templates + [displayedValue])).sorted(), id: \.self) { template in Text(verbatim: template).fixedSize().hidden().accessibilityHidden(true) }
            NativeSingleLineField(
                text: text, accessibilityLabel: accessibilityTitle, font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular), textColor: textColor, alignment: .right,
                disableAutocorrection: true, disableWritingTools: true, isEnabled: isEnabled, initiallyFocused: initiallyFocused, isFocused: $isFocused, isComposing: isComposing,
                commands: NativeFieldCommands(
                    onSubmit: { _ in
                        switch isEnabled {
                        case true:
                            _ = commit()
                            events?.record(.submit)
                            return true
                        case false: return false
                        }
                    },
                    onCancel: {
                        switch draft {
                        case .some:
                            finishDraft()
                            return true
                        case nil: return false
                        }
                    },
                    onMove: { offset, modifiers in
                        let eventModifiers = EventModifiers(appKitFlags: modifiers)
                        let delta = ValueScrubbingMath.keyboardDelta(key: offset < 0 ? .upArrow : .downArrow, modifiers: eventModifiers, axes: .vertical, layoutDirection: .leftToRight)
                        return isEnabled && delta.map { step(by: $0.y) } == true
                    }, onAdjustableStep: { direction in _ = step(by: Double(direction)) })
            ).onChange(of: isFocused) { previous, current in
                switch (previous, current, draft) {
                case (true, false, .some):
                    _ = commit()
                    editingChanged(false)
                case (false, true, .some): editingChanged(true)
                default: ()
                }
            }.onChange(of: value.bitPattern) { _, bits in (draft.map { $0.expected != bits } == true ? finishDraft : nil)?() }.onChange(of: isEnabled) { _, enabled in (enabled ? nil : finishDraft)?()
            }.onChange(of: scale) { _, _ in finishDraft() }.onDisappear(perform: finishDraft)
        }.monospacedDigit().fixedSize(horizontal: scale.hasBoundedDomain, vertical: false)

        switch scrubbing {
        case nil: unit?.font(theme.typography.caption).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
        case let axis?:
            Group { unit ?? Text(Image(systemName: axis == .horizontal ? "arrow.left.and.right" : "arrow.up.and.down")) }.font(theme.typography.caption).foregroundStyle(
                isEnabled ? theme.colors.secondary : theme.colors.disabled
            ).focusable(isEnabled).focused($isScrubFocused).focusEffectDisabled().focusVisibleRing(isFocused: isScrubFocused).accessibilityElement(children: .ignore).accessibilityLabel(title)
                .accessibilityValue(Text(verbatim: displayedValue)).valueScrubbing(
                    $value.trackingEdits(events), scale: scale, axis: axis,
                    onEditingChanged: { editing in
                        (editing ? finishDraft : nil)?()
                        onEditingChanged?(editing)
                    })
        }
    }

    // --- [EDITS]

    private func step(by offset: Double) -> Bool {
        let old = value
        let updated = commit(applying: { scale.advance($0, steps: 1, scaleMultiplier: offset) })
        return updated || value != old
    }

    private func commit(applying adjustment: ((Double) -> Double)? = nil) -> Bool {
        let current = draft.flatMap { $0.expected == value.bitPattern ? $0.text : nil }
        let parsed = current.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).wholeMatch(of: format)?.output }.flatMap { $0.isFinite ? $0 : nil }
        switch (isEnabled, current, parsed, adjustment) {
        case (false, _, _, _): return false
        case (true, nil, _, nil):
            finishDraft()
            return true
        case (true, .some, nil, _):
            validation = .invalid(Text("Enter a number.", bundle: .module))
            return false
        default:
            let committed = parsed.map { scale.snap($0) } ?? value
            let next = adjustment?(committed) ?? committed
            switch next.bitPattern == value.bitPattern ? nil : next {
            case let updated?:
                editingChanged(true)
                $value.trackingEdits(events).wrappedValue = updated
            case nil: ()
            }
            finishDraft()
            return true
        }
    }

    private func finishDraft() {
        draft = nil
        validation = .valid
        editingChanged(false)
    }

    private func editingChanged(_ began: Bool) {
        let changed = isEditing != began
        isEditing = began
        (changed ? onEditingChanged : nil)?(began)
    }
}
