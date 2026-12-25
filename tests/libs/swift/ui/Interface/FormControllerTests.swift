internal import CustomDump
internal import OrderedCollections
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private enum Field: Hashable, Sendable { case name, age }

@MainActor private final class Draft {
    var name = ""
    var age = 12
    let form = FormController<Field>()
    private var registrations: [FormRegistration] = []

    init() {
        registrations = [
            form.register(.name) { [weak self] in FieldRule<String>.nonEmpty().evaluate(self?.name ?? "") },
            form.register(.age) { [weak self] in FieldRule<Int>.range(18...120).evaluate(self?.age ?? 0) }
        ]
    }

    func leave(_ index: Int) { registrations.remove(at: index) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct FormControllerTests {
    @Test(arguments: [("", true), (" \n", true), ("a", false)]) nonisolated func aRequiredTextHoldsMoreThanBlanks(text: String, isInvalid: Bool) {
        expectNoDifference(FieldRule<String>.nonEmpty().evaluate(text).isInvalid, isInvalid)
    }

    @Test(arguments: [("ab", true), ("abc", false), ("abcde", false), ("abcdef", true), ("   ", true)]) nonisolated func bothRulesOfAPairHold(text: String, isInvalid: Bool) {
        let rule: FieldRule<String> = .length(in: 3...5) && .nonEmpty()
        expectNoDifference(rule.evaluate(text).isInvalid, isInvalid)
    }

    @Test(arguments: [("ab", false), ("abcd", true), ("abcde", false)]) nonisolated func oneRuleOfAChoiceIsEnough(text: String, isInvalid: Bool) {
        let rule: FieldRule<String> = .length(in: 2...2) || .length(in: 5...6)
        expectNoDifference(rule.evaluate(text).isInvalid, isInvalid)
    }

    @Test(arguments: [("short", true), ("longer", false)]) nonisolated func aRuleReadsAPartOfItsValue(text: String, isInvalid: Bool) {
        expectNoDifference(FieldRule<Int>.range(6...).pullback(\.count).evaluate(text).isInvalid, isInvalid)
    }

    @Test nonisolated func anErrorIsNeverHiddenByAWarning() {
        let (warning, refusal) = (FieldValidation.warning(Text(verbatim: "Weak")), FieldValidation.invalid(Text(verbatim: "Taken")))
        let pairs = [(FieldValidation.valid, warning), (warning, .valid), (warning, refusal), (refusal, warning), (.valid, refusal)]
        expectNoDifference(pairs.map { first, second in first.merging(with: second) }, [warning, warning, refusal, refusal, refusal])
        let rules = [FieldRule<Int> { _ in warning } && FieldRule { _ in refusal }, FieldRule { _ in refusal } && FieldRule { _ in warning }]
        expectNoDifference(rules.map { $0.evaluate(0) }, [refusal, refusal])
    }

    @Test func errorsShowOnceAFieldWasLeftOrTheFormSubmitted() async {
        let draft = Draft()
        expectNoDifference(draft.form.invalidFields, [.name, .age])
        #expect(!draft.form.visibleValidation(for: .name).isInvalid)
        draft.form.record(.change, for: .name)
        #expect(!draft.form.visibleValidation(for: .name).isInvalid)
        draft.form.record(.blur, for: .name)
        #expect(draft.form.visibleValidation(for: .name).isInvalid)
        #expect(!draft.form.visibleValidation(for: .age).isInvalid)
        await draft.form.submit {}
        #expect(draft.form.visibleValidation(for: .age).isInvalid)
    }

    @Test func onlyAValidFormSubmitsAndNeverTwiceAtOnce() async {
        let draft = Draft()
        var orders = 0
        let refused = await draft.form.submit { orders += 1 }
        (draft.name, draft.age) = ("Ada", 36)
        let accepted = await draft.form.submit {
            orders += 1
            let overlapping = await draft.form.submit { orders += 1 }
            #expect(!overlapping)
        }
        let again = await draft.form.submit { orders += 1 }
        expectNoDifference([refused, accepted, again], [false, true, true])
        expectNoDifference(orders, 2)
    }

    @Test func anAnswerFromAServerStandsUntilTheFieldChanges() {
        let draft = Draft()
        draft.name = "Ada"
        draft.form.setValidation(.invalid(Text(verbatim: "Taken")), for: .name)
        draft.form.record(.blur, for: .name)
        #expect(draft.form.visibleValidation(for: .name).isInvalid)
        draft.form.record(.change, for: .name)
        #expect(!draft.form.visibleValidation(for: .name).isInvalid)
        #expect(draft.form.isDirty)
        draft.form.reset()
        #expect(!draft.form.isDirty)
        expectNoDifference(draft.form.invalidFields, [.age])
    }

    @Test func aFieldLeavesTheFormWithItsRegistration() {
        let draft = Draft()
        draft.leave(1)
        expectNoDifference(draft.form.invalidFields, [.name])
        expectNoDifference(Array(draft.form.fields.keys), [.name])
    }
}
