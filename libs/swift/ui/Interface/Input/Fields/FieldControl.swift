internal import AppKit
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

public enum SecretReveal: Hashable, Sendable {
    case never
    case untilResigned
    case untilMasked
}

public enum OneTimeCodePresentation: Hashable, Sendable {
    case inline
    case segmented
}

private enum TextDisplay: Hashable {
    case plain
    case masked
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OneTimeCodeFormat: Hashable, Sendable {
    public let length: Int
    public let allowed: CharacterSet

    public init(length: Int = 6, allowed: CharacterSet = CharacterSet(charactersIn: "0"..."9")) {
        self.length = max(1, length)
        self.allowed = allowed
    }

    public func normalized(_ candidate: String) -> String { String(candidate.lazy.filter { character in character.unicodeScalars.allSatisfy(allowed.contains) }.prefix(length)) }
}

public struct FieldControlMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var contentSpacing: CGFloat?
    public var segmentedCellSpacing: CGFloat?
    public var segmentedCellVerticalPadding: CGFloat?
    public var segmentedInputOpacity: Double

    public init(contentSpacing: CGFloat? = nil, segmentedCellSpacing: CGFloat? = nil, segmentedCellVerticalPadding: CGFloat? = nil, segmentedInputOpacity: Double = 0.01) {
        self.contentSpacing = contentSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.segmentedCellSpacing = segmentedCellSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.segmentedCellVerticalPadding = segmentedCellVerticalPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.segmentedInputOpacity = segmentedInputOpacity.isFinite ? min(max(segmentedInputOpacity, 0), 1) : 0.01
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fieldControlMetrics = FieldControlMetrics.standard }

extension FloatingPointFormatStyle<Double> {
    fileprivate func number(in text: String) -> Double? {
        switch Result(catching: { try parseStrategy.parse(text) }) {
        case .success(let value): value
        case .failure: Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

extension NSPasteboard.PasteboardType {
    static let concealed = Self("org.nspasteboard.ConcealedType")
    static let transient = Self("org.nspasteboard.TransientType")
}

extension NSPasteboard {
    @MainActor func writeSecret(_ secret: String, expiringAfter ttl: Duration, on clock: some Clock<Duration> = ContinuousClock()) -> Int? {
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        [.concealed, .transient].forEach { item.setData(Data(), forType: $0) }
        clearContents()
        let revision = writeObjects([item]) ? changeCount : nil
        let expiration = clock.now.advanced(by: ttl)
        switch (revision, ttl > .zero) {
        case (let revision?, true):
            Task {
                let elapsed = await Result { try await clock.sleep(until: expiration, tolerance: nil) }
                switch elapsed {
                case .success where changeCount == revision: clearContents()
                case .success, .failure: ()
                }
            }
        case (nil, _), (.some, false): ()
        }
        return revision
    }
}

@MainActor var fieldHasMarkedText: Bool {
    let application = NSApplication.shared
    let window = application.currentEvent?.window ?? application.keyWindow
    return (window?.firstResponder as? any NSTextInputClient)?.hasMarkedText() ?? false
}

extension View {
    public func fieldControlMetrics(_ metrics: FieldControlMetrics) -> some View { environment(\.fieldControlMetrics, metrics) }

    fileprivate func textEntry(_ focus: FocusState<TextDisplay?>.Binding, as display: TextDisplay = .plain) -> some View {
        textFieldStyle(.plain).focusEffectDisabled().focused(focus, equals: display)
    }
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
    private let title: Text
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
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focus: TextDisplay?
    @State private var numericValidation: FieldValidation = .valid
    @State private var focusID = UUID()

    private var preferredFocus: TextDisplay {
        switch mode {
        case .secure: .masked
        case .plain, .multiline, .search, .numeric, .code: .plain
        }
    }

    public init(
        _ title: LocalizedStringResource, mode: FieldMode, validation: FieldValidation? = nil, chrome: FieldChrome? = nil, focus: Binding<Bool>? = nil, initiallyFocused: Bool = false,
        @ContentBuilder leading: () -> Leading = { EmptyView() }, @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = Text(title)
        self.mode = mode
        self.validation = validation
        self.chrome = chrome
        externalFocus = focus
        self.initiallyFocused = initiallyFocused
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: metrics.contentSpacing ?? theme.spacing.xs) {
            leading
            switch mode {
            case .plain(let text, let prompt, let axis): TextField(text: text.trackingEdits(formFieldEvents), prompt: prompt, axis: axis) { title }.textEntry($focus)
            case .multiline(let text, let prompt, let lineLimit): TextField(text: text.trackingEdits(formFieldEvents), prompt: prompt, axis: .vertical) { title }.lineLimit(lineLimit).textEntry($focus)
            case .secure(let text, let prompt, let reveal, let copyTTL):
                SecureEntry(title: title, text: text.trackingEdits(formFieldEvents), prompt: prompt, reveal: reveal, copyTTL: copyTTL, focus: $focus)
            case .search(let text, let prompt, let showsClearButton, let onSubmit):
                SearchEntry(title: title, text: text.trackingEdits(formFieldEvents), prompt: prompt, showsClearButton: showsClearButton, onSubmit: onSubmit, focus: $focus)
            case .numeric(let value, let scale, let format, let unit, let scrubbing, let onEditingChanged):
                let draftValidation = Binding(
                    get: { numericValidation },
                    set: { validation in
                        numericValidation = validation
                        formFieldEvents?.validateDraft(focusID, validation)
                    })
                NumericEntry(title: title, value: value, validation: draftValidation, scale: scale, format: format, unit: unit, scrubbing: scrubbing, focus: $focus, onEditingChanged: onEditingChanged)
            case .code(let text, let format, let presentation, let onComplete): CodeEntry(title: title, text: text, format: format, presentation: presentation, onComplete: onComplete, focus: $focus)
            }
            trailing
        }.onChange(of: focus) { previous, current in
            (previous != nil && current == nil ? formFieldEvents : nil)?.record(.blur)
            (externalFocus?.wrappedValue != (current != nil) ? externalFocus : nil)?.wrappedValue = current != nil
        }.onChange(of: externalFocus?.wrappedValue, initial: true) { _, requested in
            switch (requested, focus, isEnabled) {
            case (true?, nil, true): focus = preferredFocus
            case (false?, .some, _): focus = nil
            default: ()
            }
        }.onChange(of: formFieldEvents, initial: true) { previous, current in
            (previous == current ? nil : previous)?.detachFocus(focusID)
            current?.attachFocus(focusID) { focus = preferredFocus }
        }.onDisappear {
            formFieldEvents?.detachFocus(focusID)
            externalFocus?.wrappedValue = false
        }.defaultFocus($focus, initiallyFocused && isEnabled ? preferredFocus : nil).onSubmit {
            switch mode {
            case .numeric, .search: ()
            case .plain, .multiline, .secure, .code: formFieldEvents?.record(.submit)
            }
        }.modifier(FieldChromeModifier(validation: numericValidation == .valid ? validation : (validation ?? .valid).merging(with: numericValidation), chrome: chrome, isFocused: focus != nil))
    }
}

private struct SearchEntry: View {
    let title: Text
    @Binding var text: String
    let prompt: Text?
    let showsClearButton: Bool
    let onSubmit: @MainActor () -> Void
    let focus: FocusState<TextDisplay?>.Binding
    @Environment(\.theme) private var theme
    @Environment(\.fieldControlMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.formFieldEvents) private var formFieldEvents

    var body: some View {
        HStack(spacing: metrics.contentSpacing ?? theme.spacing.xs) {
            Image(systemName: "magnifyingglass").font(theme.typography.callout).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            TextField(text: $text, prompt: prompt ?? Text(.search)) { title }.textEntry(focus).accessibilityAddTraits(.isSearchField).onSubmit {
                (isEnabled && (formFieldEvents?.submit() ?? true) ? onSubmit : nil)?()
            }.onKeyPress(.escape) {
                switch (isEnabled && !fieldHasMarkedText, text.isEmpty) {
                case (true, false):
                    text = ""
                    return .handled
                case (false, _), (true, true): return .ignored
                }
            }
            (showsClearButton && !text.isEmpty ? LocalizedStringResource("Clear search", bundle: .module) : nil).map { label in
                FieldClearButton(label: label) {
                    text = ""
                    focus.wrappedValue = .plain
                }
            }
        }.motionAnimation(.micro, value: text.isEmpty)
    }
}

private struct SecureEntry: View {
    let title: Text
    @Binding var text: String
    let prompt: Text?
    let reveal: SecretReveal
    let copyTTL: Duration?
    let focus: FocusState<TextDisplay?>.Binding
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var display = TextDisplay.masked
    @State private var selection: TextSelection?
    @FocusState private var isRevealFocused: Bool

    var body: some View {
        Group {
            switch display {
            case .masked: SecureField(text: $text, prompt: prompt) { title }.textEntry(focus, as: .masked)
            case .plain: TextField(text: $text, selection: $selection, prompt: prompt) { title }.textEntry(focus).writingToolsBehavior(.disabled).autocorrectionDisabled()
            }

            (text.isEmpty ? nil : copyTTL).map { ttl in CopyFeedbackButton(Text("Copy secret", bundle: .module)) { NSPasteboard.general.writeSecret(text, expiringAfter: ttl) != nil } }

            switch reveal {
            case .never: EmptyView()
            case .untilResigned, .untilMasked:
                Button {
                    switch (display, fieldHasMarkedText) {
                    case (_, true): ()
                    case (.masked, false):
                        let fieldEditor = focus.wrappedValue == .masked ? NSApplication.shared.keyWindow?.firstResponder as? NSTextView : nil
                        selection = fieldEditor.flatMap { editor in Range(editor.selectedRange(), in: text).map { TextSelection(range: $0) } }
                        display = .plain
                        focus.wrappedValue = .plain
                    case (.plain, false):
                        display = .masked
                        focus.wrappedValue = .masked
                        selection = nil
                    }
                } label: {
                    Image(systemName: display == .masked ? "eye" : "eye.slash").font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                }.buttonStyle(.plain).focused($isRevealFocused).focusEffectDisabled().focusVisibleRing(isFocused: isRevealFocused, tier: .pill).accessibilityLabel(
                    Text(display == .masked ? "Show value" : "Hide value", bundle: .module))
            }
        }.onChange(of: reveal) {
            switch (reveal, display) {
            case (.never, .plain):
                display = .masked
                focus.wrappedValue = focus.wrappedValue == .plain ? .masked : focus.wrappedValue
                selection = nil
            case (.never, .masked), (.untilResigned, _), (.untilMasked, _): ()
            }
        }.onChange(of: focus.wrappedValue == .plain || isRevealFocused) { _, ownsFocus in (ownsFocus ? nil : remaskIfResigned)?() }.onChange(of: isEnabled) { _, enabled in
            (enabled ? nil : remaskIfResigned)?()
        }.observeWindow(onEvent: { event, _ in
            switch event {
            case .resignedKey, .willResignActive, .willMiniaturize, .willClose: remaskIfResigned()
            default: ()
            }
        })
    }

    private func remaskIfResigned() {
        switch (reveal, display) {
        case (.untilResigned, .plain):
            display = .masked
            focus.wrappedValue = nil
            selection = nil
        case (.untilResigned, .masked), (.never, _), (.untilMasked, _): ()
        }
    }
}

private struct NumericEntry: View {
    // --- [STATE]

    let title: Text
    @Binding var value: Double
    @Binding var validation: FieldValidation
    let scale: NumericScale
    let format: FloatingPointFormatStyle<Double>
    let unit: Text?
    let scrubbing: Axis?
    let focus: FocusState<TextDisplay?>.Binding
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
            TextField(text: text) { title }.multilineTextAlignment(.trailing).textEntry(focus).onSubmit {
                switch (isEnabled, fieldHasMarkedText) {
                case (true, false):
                    _ = commit()
                    events?.record(.submit)
                case (false, _), (true, true): ()
                }
            }.onChange(of: focus.wrappedValue) { previous, current in
                switch (previous, current, draft) {
                case (.plain, nil, .some):
                    _ = commit()
                    editingChanged(false)
                case (nil, .plain, .some): editingChanged(true)
                default: ()
                }
            }.onChange(of: value.bitPattern) { _, bits in (draft.map { $0.expected != bits } == true ? finishDraft : nil)?() }.onChange(of: isEnabled) { _, enabled in (enabled ? nil : finishDraft)?()
            }.onChange(of: scale) { _, _ in finishDraft() }.onDisappear(perform: finishDraft).onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                let delta = isEnabled && !fieldHasMarkedText ? ValueScrubbingMath.keyboardDelta(key: press.key, modifiers: press.modifiers, axes: .vertical, layoutDirection: .leftToRight) : nil
                switch delta {
                case let delta?: return step(by: delta.y) ? .handled : .ignored
                case nil: return .ignored
                }
            }.onKeyPress(.escape) {
                switch (draft, fieldHasMarkedText) {
                case (.some, false):
                    finishDraft()
                    return .handled
                case (nil, _), (.some, true): return .ignored
                }
            }.accessibilityLabel(unit.map { Text("\(title), \($0)", bundle: .module) } ?? title).accessibilityAdjustableAction { direction in
                switch (isEnabled, direction) {
                case (true, .increment): _ = step(by: 1)
                case (true, .decrement): _ = step(by: -1)
                default: ()
                }
            }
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
        let base = draft.flatMap { edit in edit.expected == value.bitPattern ? format.number(in: edit.text) : nil }.flatMap { $0.isFinite ? $0 : nil }
        switch (isEnabled, draft, base, adjustment) {
        case (false, _, _, _): return false
        case (true, nil, _, nil): return true
        case (true, let edit?, nil, _) where edit.expected == value.bitPattern:
            validation = .invalid(Text("Enter a number.", bundle: .module))
            return false
        default:
            let committed = base.map { scale.snap($0) } ?? value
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

private struct CodeEntry: View {
    let title: Text
    @Binding var text: String
    let format: OneTimeCodeFormat
    let presentation: OneTimeCodePresentation
    let onComplete: @MainActor (String) -> Void
    let focus: FocusState<TextDisplay?>.Binding
    @Environment(\.theme) private var theme
    @Environment(\.fieldControlMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.formFieldEvents) private var formFieldEvents
    @State private var composition: String?
    @State private var selection: TextSelection?

    private var field: some View {
        let editing = $text.trackingEdits(formFieldEvents)
        let sanitized = Binding(
            get: { composition ?? text },
            set: { typed, transaction in
                switch (isEnabled, fieldHasMarkedText) {
                case (true, true): composition = typed
                case (true, false):
                    composition = nil
                    let previous = format.normalized(text)
                    let code = format.normalized(typed)
                    editing.transaction(transaction).wrappedValue = code
                    (code.count == format.length && code != previous && code == text ? onComplete : nil)?(code)
                case (false, _): ()
                }
            })
        return TextField(text: sanitized, selection: $selection) { title }.font(theme.typography.code).monospacedDigit().textContentType(.oneTimeCode).writingToolsBehavior(.disabled)
            .autocorrectionDisabled().textEntry(focus)
    }

    var body: some View {
        Group {
            switch presentation {
            case .inline: field
            case .segmented: segmented.overlay { field.opacity(metrics.segmentedInputOpacity) }
            }
        }.onChange(of: format.normalized(text), initial: true) { _, normalized in
            switch normalized == text ? nil : normalized {
            case let updated?: text = updated
            case nil: ()
            }
        }.onChange(of: focus.wrappedValue) { _, current in composition = current == .plain ? composition : nil }
    }

    private var segmented: some View {
        let positions = Array(text.indices)
        let shape = theme.surfaceShape(.control)
        return HStack(spacing: metrics.segmentedCellSpacing ?? theme.spacing.xxs) {
            ForEach(0..<format.length, id: \.self) { offset in
                let isSelected = isEnabled && focus.wrappedValue == .plain && highlightsCell(at: offset, positions: positions)
                let value = positions.indices.contains(offset) ? String(text[positions[offset]]) : " "
                let fill = isSelected ? theme.colors[.selected] : theme.colors.surface
                let border = isSelected ? theme.colors.accent : theme.colors.borderSubtle
                Text(verbatim: value).frame(maxWidth: .infinity).font(theme.typography.code).monospacedDigit().padding(.vertical, metrics.segmentedCellVerticalPadding ?? theme.spacing.xs).background(
                    fill, in: shape
                ).hairlineBorder(border, in: shape)
            }
        }.accessibilityHidden(true)
    }

    private func highlightsCell(at offset: Int, positions: [String.Index]) -> Bool {
        let position = positions.indices.contains(offset) ? positions[offset] : text.endIndex
        return switch selection?.indices {
        case .selection(let range): range.isEmpty ? (range.lowerBound == text.endIndex ? offset == min(text.count, format.length - 1) : range.lowerBound == position) : range.contains(position)
        case .multiSelection(let ranges): ranges.contains(position)
        case nil: offset == min(text.count, format.length - 1)
        @unknown default: false
        }
    }
}
