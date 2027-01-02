internal import CustomDump
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Search
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct SymbolCatalogTests {
    private let catalog = SymbolCatalog(
        SymbolCatalog.Lists(
            order: ["0.circle", "0.circle.ar", "character.book.closed", "character.book.closed.rtl", "arrow.trianglehead.pull", "cloud", "cloud.fan", "heart"],
            subjects: [.init(key: "all", icon: "square.grid.2x2"), .init(key: "variable", icon: "slider.horizontal.3"), .init(key: "health", icon: "staroflife")],
            categories: ["heart": ["health", "variable", "multicolor"]], words: ["heart": ["love"]],
            availability: .init(symbols: ["heart": "2019"], releases: ["2025.1": ["macOS": "26.1"], "2019": ["macOS": "11.0"], "2025": ["macOS": "26.0"], "2025.10": ["macOS": "26.9"]]),
            aliases: ["a.book.closed": "character.book.closed", "a.book.closed.rtl": "character.book.closed.rtl"], filled: ["heart": "heart.fill"],
            restrictions: ["character.book.closed.rtl": "The book of the language read right to left."]))

    @Test func eachPictureIsListedOnceInTheOrderOfTheSystem() {
        expectNoDifference(catalog.symbols.ids.elements, ["0.circle", "character.book.closed", "arrow.trianglehead.pull", "cloud", "cloud.fan", "heart"])
        expectNoDifference(catalog["0.circle"]?.scripts.map(\.name), ["0.circle.ar"])
    }

    @Test(arguments: [("a.book.closed", "character.book.closed"), ("a.book.closed.rtl", "character.book.closed"), ("character.book.closed.rtl", "character.book.closed"), ("heart", "heart")])
    func aNameOfAnEarlierReleaseFindsItsSymbol(name: String, present: String) { expectNoDifference(catalog[name]?.id, present) }

    @Test func whatASymbolCanDoIsNoSubject() {
        expectNoDifference(catalog.categories.ids.elements, ["health"])
        expectNoDifference(catalog["heart"]?.categories, ["health"])
        #expect(catalog["heart"]?.filled?.name == "heart.fill")
        #expect(catalog["heart"]?.takesVariableValue ?? false)
        #expect(catalog["heart"]?.isMulticolor ?? false)
    }

    @Test func releasesFollowTheirNumbers() { expectNoDifference(catalog.releases.ids.elements, ["2019", "2025", "2025.1", "2025.10"]) }

    @Test func aSearchReadsWordsAndNames() {
        let index = catalog.index(in: Locale(identifier: "en"), readsSpokenNames: false)
        expectNoDifference(index.ranked("love").map(\.id), ["heart"])
        expectNoDifference(index.ranked("pull").map(\.id), ["arrow.trianglehead.pull"])
    }

    @Test(arguments: ["a.book.closed.rtl", "character.book.closed.rtl"]) func aDrawingForAScriptIsFoundAsTheSymbolItBelongsTo(name: String) {
        expectNoDifference(catalog.index(in: Locale(identifier: "en"), readsSpokenNames: false).ranked(name).map(\.id), ["character.book.closed"])
        expectNoDifference(catalog["character.book.closed"]?.restriction.map { String(localized: $0) }, "The book of the language read right to left.")
    }
}
