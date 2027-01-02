internal import Foundation
internal import Search
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Place: Identifiable, Equatable {
    let id: String
    let name: String
    let districts: [Self]?

    init(_ id: String, name: String? = nil, districts: [Self]? = nil) { (self.id, self.name, self.districts) = (id, name ?? id, districts) }
}

private let cities = [Place("Aachen"), Place("Berlin"), Place("Cologne")]
private let states = [Place("Aachen"), Place("Berlin", districts: [Place("Mitte"), Place("Pankow")])]
private let original: [Place] = cities.dropLast() + [Place("Bonn")]
private let renamed: [Place] = original.dropLast() + [Place("Bonn", name: "Ihringen")]

private func list(_ places: [Place], matching ids: [String]? = nil, expanded: Set<String> = [], isOffered: (String) -> Bool = { _ in true }) -> OptionList<Place> {
    OptionList(Outline(places, children: \.districts), matching: ids, expanded: expanded, isOffered: isOffered)
}

private func entries(_ places: [Place]) -> [OptionSearch<String>.Entry] {
    Outline(places, children: \.districts).rows.map { row in .init(id: row.id, parent: row.parent, isBranch: row.isBranch, text: SearchableCandidate(title: row.item.name)) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor struct OptionListTests {

    @Test func commandsRepeatWithoutHoldingASelection() {
        var chosen: [String] = []
        var clears = 0
        let selection = OptionSelection<String>(onSelect: { chosen.append($0) }, onClear: { clears += 1 })
        selection.choose("Mitte")
        selection.toggle("Mitte")
        selection.choose(nil)
        #expect(clears == 0)
        selection.select([])
        #expect(chosen == ["Mitte", "Mitte"])
        #expect(clears == 1)
        #expect(selection.ids.isEmpty)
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

    @Test func theArrowsPassALockedOptionWhoseClickSaysWhy() {
        var (reasons, choices) = (0, 0)
        let options = ["Aachen": PickerOption("Aachen"), "Berlin": PickerOption("Berlin", explain: { reasons += 1 }), "Cologne": PickerOption("Cologne")]
        let selectable = list(cities) { id in options[id]?.isOffered == true }.selectable
        #expect(RovingFocus.step(in: selectable, current: "Aachen", offset: 1) == "Cologne")
        options["Berlin"]?.activate { choices += 1 }
        #expect(reasons == 1)
        #expect(choices == 0)
    }

    // --- [OPENING]

    @Test(
        arguments: [(["Berlin"], nil, "Berlin"), (["Cologne", "Berlin"], nil, "Berlin"), (["Dresden"], nil, "Aachen"), ([], nil, "Aachen"), (["Berlin"], "Cologne", "Cologne")]
            as [(Set<String>, String?, String)]) func aListOpensAtItsHighlightThenAtTheFirstSelectedOption(selected: Set<String>, highlight: String?, start: String)
    {
        #expect(list(cities).start(from: selected, preferring: highlight) == start)
        #expect(list(cities) { _ in false }.start(from: selected, preferring: highlight) == nil)
    }

    @Test(arguments: [(["Berlin"], "Pankow"), ([], "Aachen")] as [(Set<String>, String)]) func aSelectedOptionIsReachedOnceItsBranchIsOpen(expanded: Set<String>, start: String) {
        #expect(list(states, expanded: expanded).start(from: ["Pankow"]) == start)
    }

    // --- [SEARCH]

    @Test func eachNewCatalogReadsItsVisibleOptionsOnce() {
        var reads: [String] = []
        func show(_ choices: [Place]) {
            let picker = SearchPicker("City", choices, selection: .init(Binding<String>.constant("Berlin"))) { place in
                reads.append(place.name)
                return PickerOption(place.name)
            }.searchPickerStyle(.inline())
            let host = Offscreen().host(picker, size: CGSize(width: 240, height: 160))
            host.layoutSubtreeIfNeeded()
        }
        show(original)
        #expect(reads == original.map(\.name))
        show(renamed)
        #expect(reads == (original + renamed).map(\.name))
    }

    @Test func aSearchFollowsItsOptionsAndItsLanguage() {
        let search = OptionSearch<String>()
        let (english, turkish) = (Locale(identifier: "en"), Locale(identifier: "tr"))
        let (before, after) = (entries(original), entries(renamed))
        #expect(search.ids(matching: "be", in: before, locale: english) == ["Berlin"])
        #expect(search.ids(matching: "bo", in: before, locale: english) == ["Bonn"])
        #expect(search.ids(matching: "bon", in: before, locale: english) == ["Bonn"])
        #expect(search.ids(matching: "bo", in: after, locale: english) == [])
        #expect(search.ids(matching: "ih", in: after, locale: english) == ["Bonn"])
        #expect(search.ids(matching: "ih", in: after, locale: turkish) == [])
    }

    @Test func anIdentityAppearsOnlyOnceWithOrWithoutAQuery() {
        let search = OptionSearch<String>()
        let places = cities + [Place("Berlin", name: "duplicate")]
        func matches(_ query: String) -> [Place] { search.results(in: places, matching: query, locale: Locale(identifier: "en"), using: .fuzzy) { SearchableCandidate(title: $0.name) } }
        #expect(matches("") == cities)
        #expect(matches("Berlin") == [Place("Berlin")])
        #expect(matches("duplicate").isEmpty)
    }

    @Test(arguments: [("berlin", ["Mitte", "Pankow"]), ("", nil), (nil, nil)] as [(String?, [String]?)]) func anOptionIsFoundByTheNameOfItsBranch(query: String?, found: [String]?) {
        let ids = OptionSearch<String>().ids(matching: query, in: entries(states), locale: Locale(identifier: "en"))
        #expect(ids == found)
        #expect(list(states, matching: ids).isMatched == (found != nil))
    }

    @Test func returnTakesTheBestMatchOverASelectionItAlsoFinds() {
        let found = list(cities, matching: ["Cologne", "Aachen"])
        #expect(found.shown.rows.map(\.id) == ["Cologne", "Aachen"])
        #expect(found.start(from: ["Aachen"]) == "Cologne")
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
        var selection = OptionSelection<String>($cities, limit: 2)
        var accepted = 0
        selection.didChoose = { accepted += 1 }
        selection.toggle("Berlin")
        #expect(!selection.canSelect("Cologne"))
        selection.toggle("Cologne")
        #expect(accepted == 1)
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
        arguments: [
            (-1, 2, CGRect(x: 0, y: 2, width: 40, height: 20)), (0.5, 2, CGRect(x: 25, y: 2, width: 60, height: 20)), (7, 2, CGRect(x: 50, y: 2, width: 80, height: 20)), (.nan, 2, nil),
            (0, 1, CGRect(x: 0, y: 2, width: 40, height: 20)), (0.5, 1, nil)
        ] as [(Double, Int, CGRect?)]) func theMarkOfATabStandsWhereThePageDoesOnceItsFramesAreKnown(page: Double, known: Int, expected: CGRect?)
    {
        let position = PagePosition()
        position.value = page
        let frames = [CGRect(x: 0, y: 2, width: 40, height: 20), CGRect(x: 50, y: 2, width: 80, height: 20)]
        #expect(position.frame(among: frames.enumerated().map { index, frame in index < known ? frame : nil }) == expected)
    }
}
