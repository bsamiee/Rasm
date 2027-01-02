internal import CustomDump
internal import OrderedCollections
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Field: Hashable, Sendable { case name, age }

@MainActor private final class Person {
    var name = ""
    var age = 12
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct FormControllerTests {
    private let person = Person()
    private let form = FormController<Field>()
    private var registrations: [Field: FormRegistration]

    init() {
        registrations = [
            .name: form.register(.name) { [person] in FieldRule<String>.nonEmpty().evaluate(person.name) },
            .age: form.register(.age) { [person] in FieldRule<Int>.range(18...120).evaluate(person.age) }
        ]
    }

    @Test(arguments: [("", true), (" \n", true), ("a", false)]) nonisolated static func aRequiredTextHoldsMoreThanBlanks(text: String, isInvalid: Bool) {
        expectNoDifference(FieldRule<String>.nonEmpty().evaluate(text).isInvalid, isInvalid)
    }

    @Test(arguments: [("ab", true), ("abc", false), ("abcde", false), ("abcdef", true), ("   ", true)]) nonisolated static func bothRulesOfAPairHold(text: String, isInvalid: Bool) {
        let rule: FieldRule<String> = .length(in: 3...5) && .nonEmpty()
        expectNoDifference(rule.evaluate(text).isInvalid, isInvalid)
    }

    @Test(arguments: [("ab", false), ("abcd", true), ("abcde", false)]) nonisolated static func oneRuleOfAChoiceIsEnough(text: String, isInvalid: Bool) {
        let rule: FieldRule<String> = .length(in: 2...2) || .length(in: 5...6)
        expectNoDifference(rule.evaluate(text).isInvalid, isInvalid)
    }

    @Test(arguments: [("short", true), ("longer", false)]) nonisolated static func aRuleReadsAPartOfItsValue(text: String, isInvalid: Bool) {
        expectNoDifference(FieldRule<Int>.range(6...).pullback(\.count).evaluate(text).isInvalid, isInvalid)
    }

    @Test nonisolated static func anErrorIsNeverHiddenByAWarning() {
        let (warning, refusal) = (FieldValidation.warning(Text(verbatim: "Weak")), FieldValidation.invalid(Text(verbatim: "Taken")))
        let pairs = [(FieldValidation.valid, warning), (warning, .valid), (warning, refusal), (refusal, warning), (.valid, refusal)]
        expectNoDifference(pairs.map { first, second in first.merging(with: second) }, [warning, warning, refusal, refusal, refusal])
        let rules = [FieldRule<Int> { _ in warning } && FieldRule { _ in refusal }, FieldRule { _ in refusal } && FieldRule { _ in warning }]
        expectNoDifference(rules.map { $0.evaluate(0) }, [refusal, refusal])
    }

    @Test func errorsShowOnceAFieldWasLeftOrTheFormSubmitted() async {
        expectNoDifference(form.invalidFields, [.name, .age])
        #expect(!form.visibleValidation(for: .name).isInvalid)
        form.record(.change, for: .name)
        #expect(!form.visibleValidation(for: .name).isInvalid)
        form.record(.blur, for: .name)
        #expect(form.visibleValidation(for: .name).isInvalid)
        #expect(!form.visibleValidation(for: .age).isInvalid)
        await form.submit {}
        #expect(form.visibleValidation(for: .age).isInvalid)
    }

    @Test func onlyAValidFormSubmitsAndNeverTwiceAtOnce() async {
        var orders = 0
        let refused = await form.submit { orders += 1 }
        (person.name, person.age) = ("Ada", 36)
        let accepted = await form.submit {
            orders += 1
            let overlapping = await form.submit { orders += 1 }
            #expect(!overlapping)
        }
        let again = await form.submit { orders += 1 }
        expectNoDifference([refused, accepted, again], [false, true, true])
        expectNoDifference(orders, 2)
    }

    @Test func anAnswerFromAServerStandsUntilTheFieldChanges() {
        person.name = "Ada"
        form.setValidation(.invalid(Text(verbatim: "Taken")), for: .name)
        form.record(.blur, for: .name)
        #expect(form.visibleValidation(for: .name).isInvalid)
        form.record(.change, for: .name)
        #expect(!form.visibleValidation(for: .name).isInvalid)
        #expect(form.isDirty)
        form.reset()
        #expect(!form.isDirty)
        expectNoDifference(form.invalidFields, [.age])
    }

    @Test mutating func aFieldLeavesTheFormWithItsRegistration() {
        registrations[.age] = nil
        expectNoDifference(form.invalidFields, [.name])
        expectNoDifference(Array(form.fields.keys), [.name])
    }
}
