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
        registrations = [form.register(.name) { [unowned self] in FieldRule<String>.nonEmpty().evaluate(name) }, form.register(.age) { [unowned self] in FieldRule<Int>.range(18...120).evaluate(age) }]
    }

    func leave(_ index: Int) { registrations.remove(at: index) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct FormControllerTests {
    @Test(arguments: [
        ("", [FieldRule<String>.nonEmpty()], true), (" \n", [.nonEmpty()], true), ("a", [.nonEmpty()], false), ("ab", [.length(in: 3...5)], true), ("abc", [.length(in: 3...5)], false),
        ("abcdef", [.length(in: 3...5)], true), ("   ", [.length(in: 3...5) && .nonEmpty()], true), ("ab", [.length(in: 2...2) || .length(in: 5...6)], false),
        ("abcd", [.length(in: 2...2) || .length(in: 5...6)], true), ("short", [FieldRule<Int>.range(6...).pullback(\.count)], true)
    ]) nonisolated func rulesRefuseEachSideOfTheirLimits(text: String, rules: [FieldRule<String>], isInvalid: Bool) { #expect(rules.allSatisfy { $0.evaluate(text).isInvalid == isInvalid }) }

    @Test nonisolated func anErrorIsNeverHiddenByAWarning() {
        let (warning, refusal) = (FieldValidation.warning(Text(verbatim: "Weak")), FieldValidation.invalid(Text(verbatim: "Taken")))
        let pairs = [(FieldValidation.valid, warning), (warning, .valid), (warning, refusal), (refusal, warning), (.valid, refusal)]
        expectNoDifference(pairs.map { $0.merging(with: $1) }, [warning, warning, refusal, refusal, refusal])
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
