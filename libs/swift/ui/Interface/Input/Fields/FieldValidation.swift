public import CasePaths
public import Foundation
internal import Observation
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum FieldValidation: Equatable, Sendable {
    case valid
    case warning(Text?)
    case invalid(Text?)

    var traits: (status: ValidationStatus, caption: Text?, role: Palette.Role?) {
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
    @ObservationIgnored private var mountedValidators: [FieldID: OrderedDictionary<UUID, @MainActor () -> FieldValidation>] = [:]
    @ObservationIgnored private var focusTargets: [FieldID: OrderedDictionary<UUID, @MainActor () -> Void>] = [:]
    @ObservationIgnored private var manualValidations: [FieldID: FieldValidation] = [:]
    @ObservationIgnored private var draftValidations: [FieldID: OrderedDictionary<UUID, FieldValidation>] = [:]
    @ObservationIgnored private var attempts: [FieldID: @MainActor () -> FieldValidation?] = [:]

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
        attempts[id] = nil
        manualValidations[id] = nil
        draftValidations[id] = nil
        discardUnmountedField(id)
    }

    @discardableResult public func validate(_ id: FieldID) -> FieldValidation {
        refresh([id])
        return state(for: id).validation
    }

    @discardableResult public func validateAll() -> Bool {
        refresh(fields.keys)
        return isValid
    }

    public func setValidation(_ validation: FieldValidation, for id: FieldID) {
        manualValidations[id] = validation
        refresh([id])
    }

    fileprivate func mount(_ id: FieldID, owner: UUID, validate: @escaping @MainActor () -> FieldValidation) {
        mountedValidators[id, default: [:]][owner] = validate
        refresh([id])
    }

    fileprivate func unmount(_ id: FieldID, owner: UUID) {
        mountedValidators[id]?[owner] = nil
        discardUnmountedField(id)
    }

    private func discardUnmountedField(_ id: FieldID) {
        switch (validators[id], mountedValidators[id]?.isEmpty ?? true) {
        case (nil, true):
            mountedValidators[id] = nil
            fields[id] = nil
        default: refresh([id])
        }
    }

    fileprivate func fieldEvents(for id: FieldID) -> FormFieldEvents {
        FormFieldEvents(
            controller: ObjectIdentifier(self), field: AnyHashable(id), record: { [weak self] event in self?.record(event, for: id) },
            submit: { [weak self] in
                self?.record(.submit, for: id)
                return self?.state(for: id).validation.isInvalid != true
            },
            validateDraft: { [weak self] token, validation in
                switch self?.focusTargets[id]?[token] == nil ? nil : self {
                case let owner?:
                    owner.draftValidations[id, default: [:]][token] = validation == .valid ? nil : validation
                    owner.refresh([id])
                case nil: ()
                }
            }, attachFocus: { [weak self] token, action in self?.focusTargets[id, default: [:]][token] = action },
            detachFocus: { [weak self] token in
                switch self {
                case let owner?:
                    owner.focusTargets[id]?[token] = nil
                    owner.focusTargets[id] = owner.focusTargets[id]?.isEmpty == true ? nil : owner.focusTargets[id]
                    owner.draftValidations[id]?[token] = nil
                    owner.draftValidations[id] = owner.draftValidations[id]?.isEmpty == true ? nil : owner.draftValidations[id]
                    (owner.fields[id] == nil ? nil : owner)?.refresh([id])
                case nil: ()
                }
            })
    }

    public func record(_ event: FormEvent, for id: FieldID) { refresh([id]) { field in field.events.insert(event) } }

    public func reset() {
        submissionCount = 0
        attempts = [:]
        manualValidations = [:]
        draftValidations = [:]
        refresh(fields.keys) { field in field = FormFieldState() }
    }

    private func refresh(_ ids: some Sequence<FieldID>, after edit: (inout FormFieldState) -> Void = { _ in }) {
        ids.forEach { id in
            edit(&fields[id, default: FormFieldState()])
            let attempt = attempts[id]?()
            attempts[id] = attempt == nil ? nil : attempts[id]
            let validator = mountedValidators[id]?.values.last ?? validators[id]
            let baseline = attempt ?? validator?() ?? .valid
            let draft = draftValidations[id]?.values.reduce(FieldValidation.valid) { result, validation in result.merging(with: validation) } ?? .valid
            fields[id]?.validation = baseline.merging(with: draft).merging(with: manualValidations[id] ?? .valid)
        }
    }

    // --- [COMMITS]

    @discardableResult public func submit(_ action: @MainActor () async -> Void) async -> Bool {
        switch isSubmitting ? nil : action {
        case nil: return false
        case let action?:
            submissionCount += 1
            refresh(fields.keys) { field in field.events.insert(.submit) }
            let admitted = isValid
            (admitted ? nil : invalidFields.lazy.compactMap { self.focusTargets[$0]?.values.last }.first)?()
            isSubmitting = admitted
            defer { isSubmitting = false }
            await (admitted ? action : nil)?()
            return admitted
        }
    }

    public func editableField<Value: Equatable>(
        id: FieldID, read: @escaping @MainActor (FieldID) -> Value?, rule: FieldRule<Value>, commit: @escaping @MainActor (FieldID, Value, Value, Transaction) -> Value?
    ) -> EditableField<FieldID, Value> {
        register(id) { read(id).map(rule.evaluate) ?? .valid }
        let write: @MainActor (FieldID, Value, Value, Transaction) -> Value? = { [weak self] id, expected, proposed, transaction in
            switch read(id) {
            case expected:
                let validation = rule.evaluate(proposed)
                let rejected: @MainActor () -> FieldValidation? = { read(id) == expected ? validation : nil }
                self?.attempts[id] = validation.isInvalid ? rejected : nil
                let updated = validation.isInvalid ? nil : commit(id, expected, proposed, transaction)
                self?.record(.change, for: id)
                return updated
            default: return nil
            }
        }
        return EditableField(id: id, read: read, commit: write)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

struct FormFieldEvents: Equatable {
    let controller: ObjectIdentifier
    let field: AnyHashable
    let record: @MainActor (FormEvent) -> Void
    let submit: @MainActor () -> Bool
    let validateDraft: @MainActor (UUID, FieldValidation) -> Void
    let attachFocus: @MainActor (UUID, @escaping @MainActor () -> Void) -> Void
    let detachFocus: @MainActor (UUID) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.controller == rhs.controller && lhs.field == rhs.field }
}

extension EnvironmentValues {
    @Entry public var fieldValidation: FieldValidation = .valid
    @Entry var formFieldEvents: FormFieldEvents?
}

extension View {
    public func fieldValidation(_ validation: FieldValidation) -> some View { environment(\.fieldValidation, validation) }

    public func fieldValidation<FieldID>(for id: FieldID, in form: FormController<FieldID>) -> some View {
        fieldValidation(form.visibleValidation(for: id)).environment(\.formFieldEvents, form.fieldEvents(for: id))
    }

    public func fieldValidation<FieldID, Value>(for id: FieldID, in form: FormController<FieldID>, validating value: Binding<Value>, rule: FieldRule<Value>) -> some View {
        modifier(FormFieldValidationModifier(id: id, form: form, value: value, rule: rule))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct FormFieldValidationModifier<FieldID: Hashable & Sendable, Value>: ViewModifier {
    let id: FieldID
    let form: FormController<FieldID>
    let value: Binding<Value>
    let rule: FieldRule<Value>
    @State private var owner = UUID()
    @State private var detach: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        let attachment = form.fieldEvents(for: id)
        return content.fieldValidation(form.visibleValidation(for: id)).environment(\.formFieldEvents, attachment).onChange(of: attachment, initial: true) {
            detach.take()?()
            form.mount(id, owner: owner) { rule.evaluate(value.wrappedValue) }
            detach = { form.unmount(id, owner: owner) }
        }.onChange(of: rule.evaluate(value.wrappedValue)) { form.mount(id, owner: owner) { rule.evaluate(value.wrappedValue) } }.onDisappear { detach.take()?() }
    }
}
