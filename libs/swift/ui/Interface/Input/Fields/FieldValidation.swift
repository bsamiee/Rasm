public import CasePaths
internal import Color
public import Foundation
internal import MemberwiseInit
internal import Observation
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RULES]

@CasePathable public enum FieldValidation: Equatable, Sendable {
    case valid
    case warning(Text?)
    case invalid(Text?)

    public var isInvalid: Bool { traits.status == .invalid }

    var traits: (status: ValidationStatus, caption: Text?, role: SolvedColorScheme.Role?) {
        switch self {
        case .valid: (.valid, nil, nil)
        case .warning(let caption): (.warning, caption, .warning)
        case .invalid(let caption): (.invalid, caption, .destructive)
        }
    }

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
    private var isFocused = false { didSet { latestEvent = oldValue && !isFocused ? max(latestEvent ?? .blur, .blur) : latestEvent } }

    public var validation: FieldValidation { rule.merging(with: draft).merging(with: assigned) }

    fileprivate mutating func record(_ event: FormEvent) {
        latestEvent = max(latestEvent ?? event, event)
        (isDirty, assigned) = event == .change ? (true, .valid) : (isDirty, assigned)
    }

    @MainActor fileprivate mutating func join(_ entries: some Collection<FormRegistration.Entry>) {
        let changes = entries.compactMap(\.isDirty)
        rule = entries.reduce(.valid) { joined, entry in joined.merging(with: entry.evaluate()) }
        draft = entries.reduce(.valid) { joined, entry in joined.merging(with: entry.draft) }
        isDirty = changes.isEmpty ? isDirty : changes.contains(true)
        isFocused = entries.contains(where: \.isFocused)
    }
}

@MainActor public final class FormRegistration {
    fileprivate struct Entry {
        var evaluate: @MainActor () -> FieldValidation
        var draft: FieldValidation = .valid
        var isDirty: Bool?
        var isFocused = false
        var reveal: (@MainActor () -> Void)?
    }

    private var stored: Entry?
    fileprivate var entry: Entry? {
        get { stored }
        set {
            stored = newValue
            report()
        }
    }
    private let report: @MainActor () -> Void

    fileprivate init(_ entry: Entry, report: @escaping @MainActor () -> Void) { (stored, self.report) = (entry, report) }

    fileprivate func refresh(_ evaluate: @escaping @MainActor () -> FieldValidation) { stored?.evaluate = evaluate }

    isolated deinit { report() }
}

@MainActor @Observable public final class FormController<FieldID: Hashable & Sendable> {
    private struct Member { weak var registration: FormRegistration? }

    public var trigger: FormEvent
    public private(set) var fields: OrderedDictionary<FieldID, FormFieldState> = [:]
    public private(set) var hasSubmitted = false
    public private(set) var isSubmitting = false
    fileprivate private(set) var resets = 0

    @ObservationIgnored private var members: [FieldID: [Member]] = [:]

    public init(trigger: FormEvent = .blur) { self.trigger = trigger }

    public var isDirty: Bool { fields.values.contains(where: \.isDirty) }
    public var invalidFields: [FieldID] { Array(invalidIDs) }
    public var canSubmit: Bool { !isSubmitting && invalidIDs.isEmpty }
    private var invalidIDs: some Collection<FieldID> { fields.elements.lazy.filter(\.value.validation.isInvalid).map(\.key) }

    public func register(_ id: FieldID, validate: @escaping @MainActor () -> FieldValidation) -> FormRegistration { register(id, as: FormRegistration.Entry(evaluate: validate)) }

    fileprivate func register(_ id: FieldID, as entry: FormRegistration.Entry) -> FormRegistration {
        let registration = FormRegistration(entry) { [weak self] in self?.update(id) }
        members[id, default: []].append(Member(registration: registration))
        update(id)
        return registration
    }

    public func validate() { fields.keys.forEach { update($0) } }
    public func setValidation(_ validation: FieldValidation, for id: FieldID) { update(id) { $0.assigned = validation } }

    public func visibleValidation(for id: FieldID) -> FieldValidation { visible(fields[id] ?? FormFieldState()) }

    fileprivate func visibleValidation(for id: FieldID, replacing registration: FormRegistration?, with outcome: FieldValidation) -> FieldValidation {
        var field = fields[id] ?? FormFieldState()
        let outcomes = members[id, default: []].compactMap(\.registration).map { member in member === registration ? outcome : member.entry?.evaluate() ?? .valid }
        field.rule = outcomes.isEmpty ? outcome : outcomes.reduce(.valid) { joined, next in joined.merging(with: next) }
        return visible(field)
    }

    private func entries(of id: FieldID) -> [FormRegistration.Entry] { members[id, default: []].compactMap(\.registration?.entry) }
    private func visible(_ field: FormFieldState) -> FieldValidation { hasSubmitted || field.latestEvent.map { $0 >= trigger } == true ? field.validation : .valid }

    fileprivate func update(_ id: FieldID, _ edit: (inout FormFieldState) -> Void = { _ in }) {
        members[id]?.removeAll { member in member.registration?.entry == nil }
        let entries = entries(of: id)
        var field = fields[id] ?? FormFieldState()
        edit(&field)
        field.join(entries)
        let next = entries.isEmpty ? nil : field
        switch fields[id] {
        case _ where next == nil:
            members[id] = nil
            fields[id] = nil
        case next: ()
        default: fields[id] = next
        }
    }

    public func record(_ event: FormEvent, for id: FieldID) { update(id) { $0.record(event) } }

    @discardableResult public func submit(_ action: @MainActor () async -> Void) async -> Bool {
        hasSubmitted = true
        validate()
        let refused = invalidIDs.first
        let isAdmitted = !isSubmitting && refused == nil
        let attempt = resets
        refused.flatMap { id in entries(of: id).lazy.compactMap(\.reveal).first }?()
        isSubmitting = isSubmitting || isAdmitted
        await (isAdmitted ? action : nil)?()
        isSubmitting = isSubmitting && !(isAdmitted && attempt == resets)
        return isAdmitted
    }

    public func reset() {
        resets += 1
        (hasSubmitted, isSubmitting) = (false, false)
        fields = fields.mapValues { _ in FormFieldState() }
        members.values.joined().compactMap(\.registration).forEach { member in member.entry?.isDirty = member.entry?.isDirty.map { _ in false } }
        validate()
    }
}

private struct FormFieldModifier<FieldID: Hashable & Sendable, Value: Equatable>: ViewModifier {
    private struct RegistrationID: Equatable {
        let form: ObjectIdentifier
        let field: FieldID
    }

    let id: FieldID
    let form: FormController<FieldID>
    let evaluate: Reference<@MainActor () -> FieldValidation>

    @Binding var value: Value

    @Environment(\.isEnabled) private var isEnabled

    @State private var original: Value
    @State private var draft = FieldValidation.valid
    @State private var registration: FormRegistration?
    @State private var place = ViewReference()

    @FocusState private var isFocused: Bool

    @AccessibilityFocusState private var isSpoken: Bool

    init(id: FieldID, form: FormController<FieldID>, value: Binding<Value>, rule: FieldRule<Value>?) {
        (self.id, self.form, _value) = (id, form, value)
        evaluate = Reference { @MainActor in rule?.evaluate(value.wrappedValue) ?? .valid }
        _original = State(initialValue: value.wrappedValue)
    }

    func body(content: Content) -> some View {
        let outcome = evaluate.value()
        return content.fieldValidation(form.visibleValidation(for: id, replacing: registration, with: outcome)).focused($isFocused).accessibilityFocused($isSpoken).windowAnchor(place.follow)
            .onPreferenceChange(FieldDraftKey.self) { next in
                draft = next
                registration?.entry?.draft = next
            }.onChange(of: RegistrationID(form: ObjectIdentifier(form), field: id), initial: true) {
                registration?.entry = nil
                original = value
                registration = form.register(id, as: FormRegistration.Entry(evaluate: evaluate.value, draft: draft, isDirty: false, isFocused: isFocused, reveal: isEnabled ? reveal : nil))
            }.onChange(of: evaluate) { registration?.refresh(evaluate.value) }.onChange(of: outcome) { form.update(id) }.onChange(of: value) {
                registration?.entry?.isDirty = value != original
                form.record(.change, for: id)
            }.onChange(of: form.resets) { original = value }.onChange(of: isFocused) { _, focused in registration?.entry?.isFocused = focused }.onChange(of: isEnabled) { _, enabled in
                registration?.entry?.reveal = enabled ? reveal : nil
            }.onSubmit { form.record(.submit, for: id) }
    }

    private func reveal() {
        place.view.map { view in _ = view.scrollToVisible(view.bounds) }
        (isFocused, isSpoken) = (true, true)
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
