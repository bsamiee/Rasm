public import Appearance
public import CasePaths
internal import CasePathsCore
public import Foundation
public import Interaction
internal import Observation
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable
public enum FieldValidation: Equatable, Sendable {
    case valid
    case warning(Text?)
    case invalid(Text?)

    public var status: ValidationStatus {
        switch self {
            case .valid: .valid
            case .warning: .warning(nil)
            case .invalid: .invalid(nil)
        }
    }

    public var isInvalid: Bool {
        self.is(\.invalid)
    }

    public var isWarning: Bool {
        self.is(\.warning)
    }

    public var caption: Text? {
        switch self {
            case .valid: nil
            case .warning(let message), .invalid(let message): message
        }
    }

    public var borderRole: Palette.Role? {
        switch self {
            case .valid: nil
            case .warning: .warning
            case .invalid: .destructive
        }
    }

    public var captionRole: Palette.Role {
        switch self {
            case .valid: .secondary
            case .warning: .warning
            case .invalid: .destructive
        }
    }

    public func merging(with other: Self) -> Self {
        switch (self, other) {
            case (.invalid, _): self
            case (_, .invalid): other
            case (.warning, _): self
            case (_, .warning): other
            case (.valid, .valid): .valid
        }
    }
}

public enum FormValidationTrigger: Hashable, CaseIterable, Sendable {
    case onChange
    case onBlur
    case onSubmit
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FieldRule<Value>: Sendable {
    public let evaluate: @Sendable (Value) -> FieldValidation

    public init(_ evaluate: @escaping @Sendable (Value) -> FieldValidation) {
        self.evaluate = evaluate
    }

    public static var alwaysValid: Self {
        Self { _ in .valid }
    }

    public static func && (lhs: Self, rhs: Self) -> Self {
        Self { value in
            let first = lhs.evaluate(value)
            guard !first.isInvalid else { return first }
            return first.merging(with: rhs.evaluate(value))
        }
    }

    public static func || (lhs: Self, rhs: Self) -> Self {
        Self { value in
            let first = lhs.evaluate(value)
            guard first.isInvalid else { return first }
            return rhs.evaluate(value)
        }
    }

    public func pullback<Root>(_ project: @escaping @Sendable (Root) -> Value) -> FieldRule<Root> {
        FieldRule<Root> { root in evaluate(project(root)) }
    }

    public static func predicate(
        _ check: @escaping @Sendable (Value) -> Bool,
        invalid message: LocalizedStringResource,
    ) -> Self {
        Self { value in
            check(value) ? .valid : .invalid(Text(message))
        }
    }

    public static func warning(
        _ check: @escaping @Sendable (Value) -> Bool,
        message: LocalizedStringResource,
    ) -> Self {
        Self { value in
            check(value) ? .valid : .warning(Text(message))
        }
    }
}

extension FieldRule where Value: StringProtocol & Sendable {
    public static func nonEmpty(
        trimmingWhitespace: Bool = true,
        message: LocalizedStringResource? = nil,
    ) -> Self {
        let resolvedMessage = message ?? LocalizedStringResource("This field is required.", bundle: #bundle)
        return Self { value in
            let text = trimmingWhitespace ? value.trimmingCharacters(in: .whitespacesAndNewlines) : String(value)
            return text.isEmpty ? .invalid(Text(resolvedMessage)) : .valid
        }
    }

    public static func length(
        in range: ClosedRange<Int>,
        message: LocalizedStringResource? = nil,
    ) -> Self {
        let resolvedMessage = message ?? LocalizedStringResource("Value length is out of range.", bundle: #bundle)
        return Self { value in
            range.contains(value.count) ? .valid : .invalid(Text(resolvedMessage))
        }
    }
}

extension FieldRule where Value: Comparable & Sendable {
    public static func range(
        _ bounds: ClosedRange<Value>,
        message: LocalizedStringResource? = nil,
    ) -> Self {
        let resolvedMessage = message ?? LocalizedStringResource("Value is out of range.", bundle: #bundle)
        return Self { value in
            bounds.contains(value) ? .valid : .invalid(Text(resolvedMessage))
        }
    }
}

public struct FormFieldState: Equatable, Sendable {
    public var validation: FieldValidation
    public var isDirty: Bool
    public var isTouched: Bool

    public init(
        validation: FieldValidation = .valid,
        isDirty: Bool = false,
        isTouched: Bool = false,
    ) {
        self.validation = validation
        self.isDirty = isDirty
        self.isTouched = isTouched
    }

    public func visibleValidation(trigger: FormValidationTrigger, hasSubmitted: Bool) -> FieldValidation {
        let shouldShow =
            switch trigger {
                case .onChange: isDirty || isTouched || hasSubmitted
                case .onBlur: isTouched || hasSubmitted
                case .onSubmit: hasSubmitted
            }
        return shouldShow ? validation : .valid
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class FormController<FieldID: Hashable & Sendable> {
    // --- [STATE]

    public var trigger: FormValidationTrigger
    public private(set) var fields: OrderedDictionary<FieldID, FormFieldState> = [:]
    public private(set) var submissionCount = 0
    public private(set) var isSubmitting = false

    @ObservationIgnored private var validators: [FieldID: @MainActor () -> FieldValidation] = [:]

    public init(trigger: FormValidationTrigger = .onBlur) {
        self.trigger = trigger
    }

    // --- [QUERIES]

    public var hasSubmitted: Bool {
        submissionCount > 0
    }

    public var isDirty: Bool {
        fields.values.contains(where: \.isDirty)
    }

    public var isValid: Bool {
        !fields.values.contains(where: \.validation.isInvalid)
    }

    public var canSubmit: Bool {
        !isSubmitting && isValid
    }

    public var firstInvalidField: FieldID? {
        fields.first(where: \.value.validation.isInvalid)?.key
    }

    public var invalidFields: [FieldID] {
        fields.compactMap { entry in entry.value.validation.isInvalid ? entry.key : nil }
    }

    public func state(for id: FieldID) -> FormFieldState {
        fields[id] ?? FormFieldState()
    }

    public func visibleValidation(for id: FieldID) -> FieldValidation {
        state(for: id).visibleValidation(trigger: trigger, hasSubmitted: hasSubmitted)
    }

    // --- [MUTATIONS]

    public func register(
        _ id: FieldID,
        validate: @escaping @MainActor () -> FieldValidation,
    ) {
        validators[id] = validate
        fields[id, default: FormFieldState()].validation = validate()
    }

    public func unregister(_ id: FieldID) {
        validators.removeValue(forKey: id)
        fields.removeValue(forKey: id)
    }

    @discardableResult
    public func validate(_ id: FieldID) -> FieldValidation {
        let result = validators[id]?() ?? state(for: id).validation
        fields[id, default: FormFieldState()].validation = result
        return result
    }

    @discardableResult
    public func validateAll() -> Bool {
        for id in fields.keys {
            _ = validate(id)
        }
        return isValid
    }

    public func setValidation(_ validation: FieldValidation, for id: FieldID) {
        fields[id, default: FormFieldState()].validation = validation
    }

    public func markDirty(_ id: FieldID) {
        fields[id, default: FormFieldState()].isDirty = true
        if let validator = validators[id] {
            fields[id, default: FormFieldState()].validation = validator()
        }
    }

    public func touch(_ id: FieldID) {
        fields[id, default: FormFieldState()].isTouched = true
        if let validator = validators[id] {
            fields[id, default: FormFieldState()].validation = validator()
        }
    }

    public func reset() {
        submissionCount = 0
        isSubmitting = false
        for id in fields.keys {
            let refreshed = validators[id]?() ?? .valid
            fields[id] = FormFieldState(validation: refreshed, isDirty: false, isTouched: false)
        }
    }

    @discardableResult
    public func submit(_ action: @MainActor () async -> Void) async -> Bool {
        guard !isSubmitting else { return false }
        submissionCount += 1
        for id in fields.keys {
            touch(id)
        }
        guard isValid else { return false }
        isSubmitting = true
        defer { isSubmitting = false }
        await action()
        return true
    }

    public func editableField<Value>(
        id: FieldID,
        read: @escaping @MainActor (FieldID) -> Value?,
        rule: FieldRule<Value>,
        commit: @escaping @MainActor (FieldID, Value, Value, Transaction) -> Value?,
    ) -> EditableField<FieldID, Value> {
        EditableField(
            id: id,
            read: read,
            commit: { fieldID, expected, proposed, transaction in
                let validation = rule.evaluate(proposed)
                self.setValidation(validation, for: fieldID)
                self.markDirty(fieldID)
                guard !validation.isInvalid else { return expected }
                return commit(fieldID, expected, proposed, transaction)
            },
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var fieldValidation: FieldValidation = .valid
}

extension View {
    public func fieldValidation(_ validation: FieldValidation) -> some View {
        environment(\.fieldValidation, validation)
    }

    public func fieldValidation<FieldID: Hashable & Sendable>(
        for id: FieldID,
        in form: FormController<FieldID>,
    ) -> some View {
        environment(\.fieldValidation, form.visibleValidation(for: id))
    }
}
