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

    mutating func commit<Format: ParseableFormatStyle>(to value: Binding<Value>, as format: Format, rule: FieldRule<Value>?, submitting: Bool = true)
    where Format.FormatInput == Value, Format.FormatOutput == String {
        let current = value.wrappedValue
        let refused = FieldValidation.invalid(Text(.enterAValidValue))
        switch text.map({ text in format.value(of: text).map { parsed in (parsed, rule?.evaluate(parsed) ?? .valid) } }) {
        case (_, let checked)?? where checked.isInvalid: validation = checked
        case (let parsed, let checked)?? where current == parsed: self = Self(validation: checked)
        case (let parsed, let checked)?? where current == (conflict ?? origin) && (conflict == nil || submitting):
            value.wrappedValue = parsed
            let stored = value.wrappedValue
            self = stored == parsed || format.format(stored) == format.format(parsed) ? Self(validation: checked) : Self(text: text, validation: refused, origin: origin)
        case .some(.some): (conflict, validation) = (current, .invalid(Text("This changed to \(format.format(current)) while you typed. Press Return to replace it.", bundle: .module)))
        case .some(nil): validation = refused
        case nil: ()
        }
    }
}

public struct EditableCell<Format: ParseableFormatStyle>: View where Format.FormatOutput == String, Format.FormatInput: Equatable {
    private let title: Text
    private let format: Format
    private let rule: FieldRule<Format.FormatInput>?
    @Binding private var value: Format.FormatInput

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.fieldValidation) private var inherited
    @FocusState private var isFocused: Bool
    @State private var edit = CellEdit<Format.FormatInput>()

    public init(_ title: Text, value: Binding<Format.FormatInput>, format: Format, rule: FieldRule<Format.FormatInput>? = nil) {
        self.title = title
        self.format = format
        self.rule = rule
        _value = value
    }

    public var body: some View {
        let localized = format.locale(locale)
        let shown = localized.format(value)
        let feedback = inherited.merging(with: edit.validation).traits
        return HStack(spacing: theme.spacing.xxs) {
            TextField(text: Binding(get: { edit.text ?? shown }, set: { edit.type($0, over: value, shown: shown) })) { title }.labelsHidden().textFieldStyle(.plain).focused($isFocused).onSubmit {
                edit.commit(to: $value, as: localized, rule: rule)
            }.onExitCommand(perform: edit.text.map { _ in { edit = CellEdit() } })
            feedback.caption.map { message in Image(systemName: "exclamationmark.circle").foregroundStyle(theme.colors[feedback.role ?? .destructive]).help(message).accessibilityLabel(message) }
        }.preference(key: FieldDraftKey.self, value: edit.validation).onChange(of: isFocused) { _, focused in
            switch edit.text {
            case .some where !focused: edit.commit(to: $value, as: localized, rule: rule, submitting: false)
            default: break
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ParseableFormatStyle where FormatOutput == String {
    fileprivate func value(of text: String) -> FormatInput? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let isWhole = (self as? any CustomConsumingRegexComponent).map { style in style.spans(typed) } ?? true
        return isWhole ? try? parseStrategy.parse(typed) : nil
    }
}

extension CustomConsumingRegexComponent { fileprivate func spans(_ text: String) -> Bool { text.wholeMatch(of: self) != nil } }
