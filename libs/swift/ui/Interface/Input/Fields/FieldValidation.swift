public import Appearance
public import CasePaths
public import Foundation
public import Interaction
internal import Observation
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum FieldValidation: Equatable, Sendable {
    case valid
    case warning(Text?)
    case invalid(Text?)

    public var traits: (status: ValidationStatus, caption: Text?, role: Palette.Role?) {
        switch self {
        case .valid: (.valid, nil, nil)
        case .warning(let caption): (.warning, caption, .warning)
        case .invalid(let caption): (.invalid, caption, .destructive)
        }
    }

    public var isInvalid: Bool { traits.status == .invalid }

    public func merging(with other: Self) -> Self {
        switch (self, other) {
        case (.invalid, _), (.warning, .valid), (.warning, .warning): self
        case (.valid, _), (.warning, .invalid): other
        }
    }
}

public enum FormEvent: CaseIterable, Comparable, Sendable {
    case change
    case blur
    case submit
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FieldRule<Value>: Sendable {
    public let evaluate: @Sendable (Value) -> FieldValidation

    public init(_ evaluate: @escaping @Sendable (Value) -> FieldValidation) { self.evaluate = evaluate }

    public init(_ holds: @escaping @Sendable (Value) -> Bool, otherwise refusal: FieldValidation) { evaluate = { value in holds(value) ? .valid : refusal } }

    public static func && (lhs: Self, rhs: Self) -> Self {
        Self { value in
            let first = lhs.evaluate(value)
            return first.isInvalid ? first : first.merging(with: rhs.evaluate(value))
        }
    }

    public static func || (lhs: Self, rhs: Self) -> Self {
        Self { value in
            let first = lhs.evaluate(value)
            return first.isInvalid ? rhs.evaluate(value) : first
        }
    }

    public func pullback<Root>(_ project: @escaping @Sendable (Root) -> Value) -> FieldRule<Root> { FieldRule<Root> { root in evaluate(project(root)) } }
}

extension FieldRule where Value: StringProtocol & Sendable {
    public static func nonEmpty(ignoring blanks: CharacterSet = .whitespacesAndNewlines, message: LocalizedStringResource? = nil) -> Self {
        Self({ value in !value.unicodeScalars.allSatisfy(blanks.contains) }, otherwise: .invalid(Text(message ?? LocalizedStringResource("This field is required.", bundle: .module))))
    }

    public static func length(in bounds: some RangeExpression<Int> & Sendable, message: LocalizedStringResource? = nil) -> Self {
        FieldRule<Int>.range(bounds, message: message ?? LocalizedStringResource("Value length is out of range.", bundle: .module)).pullback { value in value.count }
    }
}

extension FieldRule where Value: Comparable & Sendable {
    public static func range(_ bounds: some RangeExpression<Value> & Sendable, message: LocalizedStringResource? = nil) -> Self {
        Self({ value in bounds.contains(value) }, otherwise: .invalid(Text(message ?? LocalizedStringResource("Value is out of range.", bundle: .module))))
    }
}

public struct FormFieldState: Equatable, Sendable {
    public internal(set) var validation: FieldValidation = .valid
    public internal(set) var events: Set<FormEvent> = []

    public var isDirty: Bool { events.contains(.change) }

    public var isTouched: Bool { events.contains { event in event >= .blur } }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class FormController<FieldID: Hashable & Sendable> {
    // --- [STATE]

    public var trigger: FormEvent
    public private(set) var fields: OrderedDictionary<FieldID, FormFieldState> = [:]
    public private(set) var submissionCount = 0
    public private(set) var isSubmitting = false

    @ObservationIgnored private var validators: [FieldID: @MainActor () -> FieldValidation] = [:]

    public init(trigger: FormEvent = .blur) { self.trigger = trigger }

    // --- [QUERIES]

    public var hasSubmitted: Bool { submissionCount > 0 }

    public var isDirty: Bool { fields.values.contains(where: \.isDirty) }

    public var isValid: Bool { firstInvalidField == nil }

    public var canSubmit: Bool { !isSubmitting && isValid }

    public var firstInvalidField: FieldID? { fields.first(where: \.value.validation.isInvalid)?.key }

    public var invalidFields: [FieldID] { fields.lazy.filter(\.value.validation.isInvalid).map(\.key) }

    public func state(for id: FieldID) -> FormFieldState { fields[id] ?? FormFieldState() }

    public func visibleValidation(for id: FieldID) -> FieldValidation {
        let field = state(for: id)
        return hasSubmitted || field.events.contains(where: { event in event >= trigger }) ? field.validation : .valid
    }

    // --- [VALIDATION]

    public func register(_ id: FieldID, validate: @escaping @MainActor () -> FieldValidation) {
        validators[id] = validate
        refresh([id])
    }

    public func unregister(_ id: FieldID) {
        validators[id] = nil
        fields[id] = nil
    }

    @discardableResult public func validate(_ id: FieldID) -> FieldValidation {
        refresh([id])
        return state(for: id).validation
    }

    @discardableResult public func validateAll() -> Bool {
        refresh(fields.keys)
        return isValid
    }

    public func setValidation(_ validation: FieldValidation, for id: FieldID) { fields[id, default: FormFieldState()].validation = validation }

    public func record(_ event: FormEvent, for id: FieldID) { refresh([id]) { field in field.events.insert(event) } }

    public func reset() {
        submissionCount = 0
        refresh(fields.keys) { field in field = FormFieldState() }
    }

    private func refresh(_ ids: some Sequence<FieldID>, after edit: (inout FormFieldState) -> Void = { _ in }) {
        ids.forEach { id in
            edit(&fields[id, default: FormFieldState()])
            validators[id].map { validate in setValidation(validate(), for: id) }
        }
    }

    // --- [COMMITS]

    @discardableResult public func submit(_ action: @escaping @MainActor () async -> Void) async -> Bool {
        let admitted = isSubmitting ? nil : begin(action)
        await admitted?()
        isSubmitting = isSubmitting && admitted == nil
        return admitted != nil
    }

    private func begin(_ action: @escaping @MainActor () async -> Void) -> (@MainActor () async -> Void)? {
        submissionCount += 1
        refresh(fields.keys) { field in field.events.insert(.submit) }
        isSubmitting = isValid
        return isSubmitting ? action : nil
    }

    public func editableField<Value>(
        id: FieldID, read: @escaping @MainActor (FieldID) -> Value?, rule: FieldRule<Value>, commit: @escaping @MainActor (FieldID, Value, Value, Transaction) -> Value?
    ) -> EditableField<FieldID, Value> {
        EditableField(id: id, read: read) { id, expected, proposed, transaction in
            let validation = rule.evaluate(proposed)
            self.fields[id, default: FormFieldState()].events.insert(.change)
            self.setValidation(validation, for: id)
            return validation.isInvalid ? expected : commit(id, expected, proposed, transaction)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fieldValidation: FieldValidation = .valid }

extension View {
    public func fieldValidation(_ validation: FieldValidation) -> some View { environment(\.fieldValidation, validation) }

    public func fieldValidation<FieldID>(for id: FieldID, in form: FormController<FieldID>) -> some View { fieldValidation(form.visibleValidation(for: id)) }
}
