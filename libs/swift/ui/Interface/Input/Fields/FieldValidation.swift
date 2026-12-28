public import CasePaths
internal import Color
public import Foundation
internal import MemberwiseInit
internal import Observation
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable public enum FieldValidation: Equatable, Sendable {
    case valid
    case warning(Text?)
    case invalid(Text?)

    var traits: (status: ValidationStatus, caption: Text?, role: SolvedColorScheme.Role?) {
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

@MemberwiseInit(.public) public struct FieldRule<Value>: Sendable {
    @Init(label: "_") public let evaluate: @Sendable (Value) -> FieldValidation

    public init(_ holds: @escaping @Sendable (Value) -> Bool, otherwise refusal: FieldValidation) { evaluate = { holds($0) ? .valid : refusal } }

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

    public func pullback<Root>(_ project: @escaping @Sendable (Root) -> Value) -> FieldRule<Root> { FieldRule<Root> { evaluate(project($0)) } }
}

extension FieldRule where Value: StringProtocol & Sendable {
    public static func nonEmpty(ignoring blanks: CharacterSet = .whitespacesAndNewlines, message: LocalizedStringResource? = nil) -> Self {
        Self({ !$0.unicodeScalars.allSatisfy(blanks.contains) }, otherwise: .invalid(Text(message ?? LocalizedStringResource("This field is required.", bundle: .module))))
    }

    public static func length(in bounds: some RangeExpression<Int> & Sendable, message: LocalizedStringResource? = nil) -> Self {
        FieldRule<Int>.range(bounds, message: message ?? LocalizedStringResource("Value length is out of range.", bundle: .module)).pullback { $0.count }
    }
}

extension FieldRule where Value: Comparable & Sendable {
    public static func range(_ bounds: some RangeExpression<Value> & Sendable, message: LocalizedStringResource? = nil) -> Self {
        Self({ bounds.contains($0) }, otherwise: .invalid(Text(message ?? LocalizedStringResource("Value is out of range.", bundle: .module))))
    }
}

struct FieldDraftKey: PreferenceKey {
    static let defaultValue = FieldValidation.valid

    static func reduce(value: inout FieldValidation, nextValue: () -> FieldValidation) { value = value.merging(with: nextValue()) }
}

// --- [FORMS]

public enum FormEvent: CaseIterable, Comparable, Sendable { case change, blur, submit }

public struct FormFieldState: Equatable, Sendable {
    fileprivate(set) var rule: FieldValidation = .valid
    fileprivate(set) var draft: FieldValidation = .valid
    fileprivate(set) var assigned: FieldValidation = .valid
    public fileprivate(set) var isDirty = false
    public fileprivate(set) var latestEvent: FormEvent?
    fileprivate(set) var isFocused = false { didSet { latestEvent = oldValue && !isFocused ? max(latestEvent ?? .blur, .blur) : latestEvent } }

    public var validation: FieldValidation { rule.merging(with: draft).merging(with: assigned) }

    fileprivate mutating func record(_ event: FormEvent) {
        latestEvent = max(latestEvent ?? event, event)
        (isDirty, assigned) = event == .change ? (true, .valid) : (isDirty, assigned)
    }
}

@MemberwiseInit(.fileprivate) @MainActor public final class FormRegistration {
    @Init(.fileprivate) private let remove: (ObjectIdentifier) -> Void

    isolated deinit { remove(ObjectIdentifier(self)) }
}

@MainActor @Observable public final class FormController<FieldID: Hashable & Sendable> {
    public var trigger: FormEvent
    public private(set) var fields: OrderedDictionary<FieldID, FormFieldState> = [:]
    public private(set) var hasSubmitted = false
    public private(set) var isSubmitting = false
    fileprivate private(set) var resets = 0
    fileprivate private(set) var focusRequest: (id: FieldID?, attempt: Int) = (nil, 0)
    @ObservationIgnored private var rules: [FieldID: OrderedDictionary<ObjectIdentifier, () -> FieldValidation>] = [:]

    public init(trigger: FormEvent = .blur) { self.trigger = trigger }

    public var isDirty: Bool { fields.values.contains(where: \.isDirty) }

    private var invalidIDs: some Collection<FieldID> { fields.elements.lazy.filter(\.value.validation.isInvalid).map(\.key) }

    public var invalidFields: [FieldID] { Array(invalidIDs) }

    public var canSubmit: Bool { !isSubmitting && invalidIDs.isEmpty }

    // --- [VALIDATION]

    public func register(_ id: FieldID, validate: @escaping @MainActor () -> FieldValidation) -> FormRegistration {
        let registration = FormRegistration { [weak self] in self?.remove($0, from: id) }
        rules[id, default: [:]][ObjectIdentifier(registration)] = validate
        update(id)
        return registration
    }

    private func remove(_ registration: ObjectIdentifier, from id: FieldID) {
        let remaining = rules[id]?.filter { $0.key != registration }
        rules[id] = remaining?.isEmpty == true ? nil : remaining
        fields = fields.filter { $0.key != id || rules[id] != nil }
        validate()
    }

    public func validate() { fields.keys.forEach { update($0) } }

    public func setValidation(_ validation: FieldValidation, for id: FieldID) { update(id) { $0.assigned = validation } }

    public func visibleValidation(for id: FieldID) -> FieldValidation {
        let field = fields[id] ?? FormFieldState()
        return hasSubmitted || field.latestEvent.map { $0 >= trigger } == true ? field.validation : .valid
    }

    fileprivate func update(_ id: FieldID, _ edit: (inout FormFieldState) -> Void = { _ in }) {
        var next = fields
        edit(&next[id, default: FormFieldState()])
        next[id]?.rule = rules[id, default: [:]].values.reduce(.valid) { joined, validate in joined.merging(with: validate()) }
        fields = next
    }

    // --- [EVENTS]

    public func record(_ event: FormEvent, for id: FieldID) { update(id) { $0.record(event) } }

    @discardableResult public func submit(_ action: @MainActor () async -> Void) async -> Bool {
        switch isSubmitting {
        case true: return false
        case false:
            hasSubmitted = true
            validate()
            let refused = invalidIDs.first
            focusRequest = (refused, focusRequest.attempt + 1)
            isSubmitting = refused == nil
            defer { isSubmitting = false }
            await (refused == nil ? action : nil)?()
            return refused == nil
        }
    }

    public func reset() {
        resets += 1
        hasSubmitted = false
        fields = fields.mapValues { _ in FormFieldState() }
        validate()
    }
}

@MainActor private final class LatestRule {
    private(set) var evaluate: () -> FieldValidation = { .valid }

    func outcome<Value>(of value: Binding<Value>, by rule: FieldRule<Value>?) -> FieldValidation {
        evaluate = { rule?.evaluate(value.wrappedValue) ?? .valid }
        return evaluate()
    }
}

private struct FormFieldModifier<FieldID: Hashable & Sendable, Value: Equatable>: ViewModifier {
    private struct Field: Equatable {
        let id: FieldID
        let form: ObjectIdentifier
    }

    let id: FieldID
    let form: FormController<FieldID>
    @Binding var value: Value
    let rule: FieldRule<Value>?

    @State private var original: Value
    @State private var latest = LatestRule()
    @State private var registration: FormRegistration?
    @FocusState private var isFocused: Bool

    init(id: FieldID, form: FormController<FieldID>, value: Binding<Value>, rule: FieldRule<Value>?) {
        (self.id, self.form, _value, self.rule) = (id, form, value, rule)
        _original = State(initialValue: value.wrappedValue)
    }

    func body(content: Content) -> some View {
        let outcome = latest.outcome(of: $value, by: rule)
        content.fieldValidation(form.visibleValidation(for: id)).focused($isFocused).onChange(of: Field(id: id, form: ObjectIdentifier(form)), initial: true) { [weak latest] in
            registration = form.register(id) { [weak latest] in latest?.evaluate() ?? .valid }
        }.onChange(of: outcome) { form.update(id) }.onChange(of: value) {
            form.update(id) { field in
                field.record(.change)
                field.isDirty = value != original
            }
        }.onChange(of: form.resets) { original = value }.onChange(of: isFocused) { _, focused in form.update(id) { $0.isFocused = focused } }.onChange(of: form.focusRequest.attempt) {
            isFocused = isFocused || form.focusRequest.id == id
        }.onSubmit { form.record(.submit, for: id) }.onPreferenceChange(FieldDraftKey.self) { draft in form.update(id) { $0.draft = draft } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var fieldValidation: FieldValidation = .valid }

extension View {
    public func fieldValidation(_ validation: FieldValidation) -> some View { transformEnvironment(\.fieldValidation) { $0 = $0.merging(with: validation) } }

    public func formField<FieldID, Value: Equatable>(_ id: FieldID, in form: FormController<FieldID>, value: Binding<Value>, rule: FieldRule<Value>? = nil) -> some View {
        modifier(FormFieldModifier(id: id, form: form, value: value, rule: rule))
    }
}
