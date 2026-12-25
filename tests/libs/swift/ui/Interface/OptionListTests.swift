internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct OptionListTests {
    @MainActor private final class Choice<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
        var binding: Binding<Value> { Binding(get: { self.value }, set: { self.value = $0 }) }
    }

    // --- [KEYS]

    @Test(arguments: [EventModifiers(), .numericPad, [.numericPad, .capsLock]]) func upAndDownMoveThroughAListAsAKeyboardSendsThem(modifiers: EventModifiers) {
        #expect(KeyEquivalent.upArrow.listOffset(with: modifiers) == -1)
        #expect(KeyEquivalent.downArrow.listOffset(with: modifiers) == 1)
        #expect(KeyEquivalent.leftArrow.listOffset(with: modifiers) == nil)
    }

    @Test(arguments: [EventModifiers.shift, .option, .command, .control]) func anArrowWithAHeldModifierStaysWithTheField(modifiers: EventModifiers) {
        #expect(KeyEquivalent.downArrow.listOffset(with: [modifiers, .numericPad]) == nil)
    }

    // --- [OPENING]

    @Test func aListOpensAtTheSelectedOption() {
        let cities = ["Aachen", "Berlin", "Cologne"]
        #expect(OptionSelection.single(Choice("Berlin").binding).start(in: cities) == "Berlin")
        #expect(OptionSelection.optional(Choice("Cologne" as String?).binding).start(in: cities) == "Cologne")
        #expect(OptionSelection.multiple(Choice(["Cologne", "Berlin"]).binding).start(in: cities) == "Berlin")
        #expect(OptionSelection.optional(Choice(nil as String?).binding).start(in: cities) == "Aachen")
        #expect(OptionSelection.single(Choice("Dresden").binding).start(in: cities) == "Aachen")
        #expect(OptionSelection.single(Choice("Berlin").binding).start(in: []) == nil)
    }

    @Test func returnOnTheSelectedOptionKeepsIt() {
        let city = Choice("Berlin" as String?)
        OptionSelection.optional(city.binding).choose("Berlin")
        #expect(city.value == "Berlin")
        OptionSelection.optional(city.binding).choose("Aachen")
        #expect(city.value == "Aachen")

        let cities = Choice<Set<String>>(["Berlin"])
        OptionSelection.multiple(cities.binding).choose("Berlin")
        #expect(cities.value.isEmpty)
    }

    // --- [SELECTION]

    @Test func aRequiredChoiceNeverEmpties() {
        let city = Choice("Aachen")
        let selection = OptionSelection.single(city.binding)
        selection.toggle("Berlin")
        #expect(city.value == "Berlin")
        selection.toggle("Berlin")
        selection.clear()
        #expect(city.value == "Berlin")
    }

    @Test func anOptionalChoiceEmptiesAtItsSecondClick() {
        let city = Choice(nil as String?)
        let selection = OptionSelection.optional(city.binding)
        selection.toggle("Aachen")
        #expect(city.value == "Aachen")
        selection.toggle("Aachen")
        #expect(city.value == nil)
    }

    @Test func aFullChoiceTakesNoMoreUntilOneLeaves() {
        let cities = Choice<Set<String>>(["Aachen"])
        let selection = OptionSelection.multiple(cities.binding, limit: 2)
        selection.toggle("Berlin")
        #expect(!selection.canSelect("Cologne"))
        selection.toggle("Cologne")
        #expect(cities.value == ["Aachen", "Berlin"])
        selection.toggle("Aachen")
        #expect(selection.canSelect("Cologne"))
        #expect(cities.value == ["Berlin"])
    }
}
