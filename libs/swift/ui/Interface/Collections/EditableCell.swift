public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct CellEdit: Equatable {
    var text: String?
    var validation = FieldValidation.valid

    mutating func commit<Format: ParseableFormatStyle>(to value: Binding<Format.FormatInput>, as format: Format, rule: FieldRule<Format.FormatInput>?)
    where Format.FormatOutput == String, Format.FormatInput: Equatable {
        let refused = FieldValidation.invalid(Text(.enterAValidValue))
        switch text.map({ text in format.value(of: text).map { parsed in (parsed, rule?.evaluate(parsed) ?? .valid) } }) {
        case (let parsed, let checked)?? where !checked.isInvalid:
            value.wrappedValue = parsed
            self = value.wrappedValue == parsed ? Self(validation: checked) : Self(text: text, validation: refused)
        case (_, let checked)??: validation = checked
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
    @State private var edit = CellEdit()

    public init(_ title: Text, value: Binding<Format.FormatInput>, format: Format, rule: FieldRule<Format.FormatInput>? = nil) {
        self.title = title
        self.format = format
        self.rule = rule
        _value = value
    }

    public var body: some View {
        let localized = format.locale(locale)
        let feedback = inherited.merging(with: edit.validation).traits
        let commit = { edit.commit(to: $value, as: localized, rule: rule) }
        return HStack(spacing: theme.spacing.xxs) {
            TextField(text: Binding(get: { edit.text ?? localized.format(value) }, set: { edit = CellEdit(text: $0) })) { title }.labelsHidden().textFieldStyle(.plain).focused($isFocused).onSubmit(
                commit
            ).onExitCommand(perform: edit.text.map { _ in { edit = CellEdit() } })
            feedback.caption.map { message in Image(systemName: "exclamationmark.circle").foregroundStyle(theme.colors[feedback.role ?? .destructive]).help(message).accessibilityLabel(message) }
        }.preference(key: FieldDraftKey.self, value: edit.validation).onChange(of: isFocused, commit)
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
