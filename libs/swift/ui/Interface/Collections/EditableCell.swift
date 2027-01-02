internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct CellEdit<Value: Equatable>: Equatable {
    private(set) var text: String?
    private(set) var validation = FieldValidation.valid
    private var origin: Value?
    private var conflict: Value?

    mutating func type(_ typed: String, over value: Value, shown: String) { self = typed == shown ? Self() : Self(text: typed, origin: origin ?? value) }

    @discardableResult @MainActor mutating func commit<Format: ParseableFormatStyle>(to value: Binding<Value>, as format: Format, rule: FieldRule<Value>?, submitting: Bool = true) -> Bool
    where Format.FormatInput == Value, Format.FormatOutput == String {
        let current = value.wrappedValue
        let refused = FieldValidation.invalid(Text(.enterAValidValue))
        let draft = text.map { text in format.value(of: text).map { parsed in (value: parsed, validation: rule?.evaluate(parsed) ?? .valid) } }
        let isConfirmed = current == (conflict ?? origin) && (conflict == nil || submitting)
        let accepted = draft.flatMap { draft in draft.flatMap { isConfirmed && !$0.validation.isInvalid ? $0.value : nil } }
        value.commit(accepted ?? current)
        let stored = value.wrappedValue
        self =
            switch draft {
            case nil: self
            case .some(nil): Self(text: text, validation: refused, origin: origin, conflict: conflict)
            case (_, let validation)?? where validation.isInvalid: Self(text: text, validation: validation, origin: origin, conflict: conflict)
            case (let parsed, let validation)?? where parsed == stored || accepted != nil && format.format(stored) == format.format(parsed): Self(validation: validation)
            case .some(.some) where accepted != nil: Self(text: text, validation: refused, origin: origin)
            case .some(.some):
                Self(
                    text: text, validation: .invalid(Text("This changed to \(format.format(current)) while you typed. Press Return to replace it.", bundle: .module)), origin: origin, conflict: current
                )
            }
        return text == nil
    }
}

public struct EditableCell<Format: ParseableFormatStyle>: View where Format.FormatOutput == String, Format.FormatInput: Equatable {
    private let title: Text
    private let format: Format
    private let rule: FieldRule<Format.FormatInput>?
    private let isEditing: Binding<Bool>?

    @Binding private var value: Format.FormatInput

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.fieldValidation) private var inherited

    @FocusState private var isFocused: Bool

    @State private var edit = CellEdit<Format.FormatInput>()

    public init(_ title: Text, value: Binding<Format.FormatInput>, format: Format = TrimmedTextFormat(), rule: FieldRule<Format.FormatInput>? = nil, isEditing: Binding<Bool>? = nil) {
        self.title = title
        self.format = format
        self.rule = rule
        self.isEditing = isEditing
        _value = value
    }

    public var body: some View {
        let localized = format.locale(locale)
        let shown = localized.format(value)
        let feedback = inherited.merging(with: edit.validation).traits
        let exit: (() -> Void)? = edit.text == nil && isEditing == nil ? nil : { cancel() }
        let text = Binding(get: { edit.text ?? shown }, set: { edit.type($0, over: value, shown: shown) })
        return HStack(spacing: theme.spacing.xxs) {
            TextField(text: text) { title }.labelsHidden().textFieldStyle(.plain).focused($isFocused).onSubmit {
                let committed = edit.commit(to: $value, as: localized, rule: rule)
                isEditing?.commit(!committed)
            }.onExitCommand(perform: exit)
            feedback.caption.map { message in Glyph(theme.failureIcon, label: message).foregroundStyle(theme.colors[feedback.role ?? .destructive]).help(message) }
        }.preference(key: FieldDraftKey.self, value: edit.validation).onAppear { isFocused = isEditing?.wrappedValue ?? isFocused }.onChange(of: isFocused) { _, focused in
            switch focused {
            case true: isEditing?.commit(true)
            case false:
                let committed = edit.commit(to: $value, as: localized, rule: rule, submitting: false)
                isEditing?.commit(!committed)
            }
        }
    }

    private func cancel() {
        edit = CellEdit()
        isEditing?.commit(false)
    }
}

public struct TrimmedTextFormat: ParseableFormatStyle, ParseStrategy, Sendable {
    public init() {}

    public var parseStrategy: Self { self }
    public func parse(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    public func format(_ value: String) -> String { value }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ParseableFormatStyle where FormatOutput == String {
    fileprivate func value(of text: String) -> FormatInput? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (self as? any CustomConsumingRegexComponent)?.spans(typed) == false ? nil : try? parseStrategy.parse(typed)
    }
}

extension CustomConsumingRegexComponent { fileprivate func spans(_ text: String) -> Bool { text.wholeMatch(of: self) != nil } }
