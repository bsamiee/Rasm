internal import Foundation
internal import Search
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Place: Identifiable, Equatable {
    let id: String
    var name: String
    var districts: [Self]?

    init(_ id: String, name: String? = nil, districts: [Self]? = nil) { (self.id, self.name, self.districts) = (id, name ?? id, districts) }
}

private let english = Locale(identifier: "en")

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct OptionListTests {
    private func list(_ places: [Place], revealing selected: Set<String> = []) -> OptionList<Place> {
        var list = OptionList<Place>()
        list.fill(places, children: \.districts, revealing: selected)
        return list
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

    @Test func theArrowsPassALockedOptionThatSaysWhy() {
        var reasons = 0
        let options = ["Aachen": PickerOption("Aachen"), "Berlin": PickerOption("Berlin").unavailableOption { reasons += 1 }, "Cologne": PickerOption("Cologne")]
        var cities = list([Place("Aachen"), Place("Berlin"), Place("Cologne")])
        cities.highlighted = "Aachen"
        let next = cities.step(by: 1) { options[$0.id]?.isOffered == true }
        #expect(next?.id == "Cologne")
        #expect(next?.index == 1)
        options["Berlin"]?.explain?()
        #expect(reasons == 1)
    }

    // --- [OPENING]

    @Test(arguments: [(["Berlin"], "Berlin"), (["Cologne", "Berlin"], "Berlin"), (["Dresden"], "Aachen"), ([], "Aachen")] as [(Set<String>, String)]) func aListOpensAtTheFirstSelectedOption(
        selected: Set<String>, start: String
    ) {
        let cities = list([Place("Aachen"), Place("Berlin"), Place("Cologne")], revealing: selected)
        #expect(cities.start(from: selected) { _ in true } == start)
        #expect(cities.start(from: selected) { _ in false } == nil)
    }

    @Test func aTreeOpensAtASelectedOptionInsideItsBranch() {
        let cities = list([Place("Aachen"), Place("Berlin", districts: [Place("Mitte"), Place("Pankow")])], revealing: ["Pankow"])
        #expect(cities.start(from: ["Pankow"]) { _ in true } == "Pankow")
    }

    // --- [SEARCH]

    @Test func typingReadsEachOptionOnceAndARenamedOneAgain() {
        var reads = 0
        let describe = { (place: Place) -> SearchableCandidate in
            reads += 1
            return SearchableCandidate(title: place.name)
        }
        var cities = list([Place("Aachen"), Place("Berlin"), Place("Bonn")])
        cities.search("b", locale: english, text: describe)
        cities.search("bo", locale: english, text: describe)
        #expect(cities.shown.rows.map(\.id) == ["Bonn"])
        #expect(reads == 3)

        cities.fill([Place("Aachen"), Place("Berlin"), Place("Bonn", name: "Dresden")])
        cities.search("dres", locale: english, text: describe)
        #expect(cities.shown.rows.map(\.id) == ["Bonn"])
    }

    @Test func anOptionIsFoundByTheNameOfItsBranch() {
        var cities = list([Place("Aachen"), Place("Berlin", districts: [Place("Mitte"), Place("Pankow")])])
        cities.search("berlin", locale: english) { SearchableCandidate(title: $0.name) }
        #expect(cities.shown.rows.map(\.id) == ["Mitte", "Pankow"])
        cities.search("", locale: english) { SearchableCandidate(title: $0.name) }
        #expect(cities.shown.rows.count == 4)
    }

    // --- [SELECTION]

    @Test func returnOnTheSelectedOptionKeepsIt() {
        @Binding(storing: "Berlin") var city: String?
        OptionSelection<String>($city).choose("Berlin")
        #expect(city == "Berlin")
        OptionSelection<String>($city).choose("Aachen")
        #expect(city == "Aachen")

        @Binding(storing: ["Berlin"]) var cities: Set<String>
        OptionSelection<String>($cities, limit: nil).choose("Berlin")
        #expect(cities.isEmpty)
    }

    @Test func aRequiredChoiceNeverEmpties() {
        @Binding(storing: "Aachen") var city: String
        let selection = OptionSelection<String>($city)
        selection.toggle("Berlin")
        #expect(city == "Berlin")
        selection.toggle("Berlin")
        selection.select([])
        #expect(city == "Berlin")
    }

    @Test func anOptionalChoiceEmptiesAtItsSecondClick() {
        @Binding(storing: nil) var city: String?
        let selection = OptionSelection<String>($city)
        selection.toggle("Aachen")
        #expect(city == "Aachen")
        selection.toggle("Aachen")
        #expect(city == nil)
    }

    @Test func aFullChoiceTakesNoMoreUntilOneLeaves() {
        @Binding(storing: ["Aachen"]) var cities: Set<String>
        let selection = OptionSelection<String>($cities, limit: 2)
        selection.toggle("Berlin")
        #expect(!selection.canSelect("Cologne"))
        selection.toggle("Cologne")
        #expect(cities == ["Aachen", "Berlin"])
        selection.toggle("Aachen")
        #expect(selection.canSelect("Cologne"))
        #expect(cities == ["Berlin"])
    }

    @Test func selectingAllFillsAChoiceInTheOrderShownAndThenEmptiesIt() throws {
        @Binding(storing: ["Cologne"]) var cities: Set<String>
        let selection = OptionSelection<String>($cities, limit: 3)
        let shown = ["Aachen", "Berlin", "Cologne", "Dresden"]
        let filling = try #require(selection.bulk(over: shown))
        #expect(filling.selects)
        #expect(filling.ids == ["Aachen", "Berlin", "Cologne"])
        let emptying = try #require(selection.bulk(over: ["Cologne"]))
        #expect(!emptying.selects)
        #expect(emptying.ids.isEmpty)
    }

    // --- [TABS]

    @Test(
        arguments: [(-1, CGRect(x: 0, y: 2, width: 40, height: 20)), (0.5, CGRect(x: 25, y: 2, width: 60, height: 20)), (7, CGRect(x: 50, y: 2, width: 80, height: 20)), (.nan, nil)]
            as [(Double, CGRect?)]) func theMarkOfATabStandsWhereThePageDoes(page: Double, expected: CGRect?)
    {
        let position = PagePosition()
        position.value = page
        #expect(position.frame(among: [CGRect(x: 0, y: 2, width: 40, height: 20), CGRect(x: 50, y: 2, width: 80, height: 20)]) == expected)
    }
}
