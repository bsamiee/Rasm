internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import TestSupport
internal import Testing

@testable internal import Search

// --- [FIXTURES] ------------------------------------------------------------------------

private let locale = Locale(identifier: "en_US_POSIX")

private let catalog: [SearchableCandidate] = [
    .init(title: "Zeta", subtitle: "Run open window"), .init(title: "Alpha", keywords: ["open"]), .init(title: "o__p__e__n"), .init(title: "o_p_e_n"), .init(title: "n"), .init(title: "Reopen Window"),
    .init(title: "Open Window"), .init(title: "Open"), .init(title: "Unrelated")
]

private func emphasized(_ text: String, _ ranges: [Range<String.Index>]?) -> [String]? { ranges?.map { String(text[$0]) } }

private func shows(_ query: String, in candidate: SearchableCandidate, matching: SearchMatcher.Matching, folding: String.CompareOptions) -> Bool {
    func folded(_ text: String) -> String { text.folding(options: folding, locale: locale).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
    func words(_ text: String) -> [Substring] { text.split { !$0.isLetter && !$0.isNumber } }
    let (phrase, title, others) = (folded(query), folded(candidate.title), (candidate.keywords + [candidate.subtitle ?? ""]).map(folded))
    let wanted = words(phrase)
    let inPhrase = phrase.isEmpty || title.contains(phrase) || ((matching == .phrase || wanted.isEmpty) && others.contains { $0.contains(phrase) })
    func usesDistinctWords() -> Bool {
        var starts = ([title] + others).flatMap(words)
        return wanted.sorted { first, second in first.count > second.count }.allSatisfy { word in starts.firstIndex { $0.hasPrefix(word) }.map { starts.remove(at: $0) } != nil }
    }
    func spellsInOrder() -> Bool {
        var remaining = title[...]
        return wanted.joined().allSatisfy { letter in remaining.firstIndex(of: letter).map { index in remaining = title[title.index(after: index)...] } != nil }
    }
    return inPhrase || (!wanted.isEmpty && matching != .phrase && (usesDistinctWords() || (matching == .fuzzy && spellsInOrder())))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SearchTests {
    @Test(
        arguments: [
            (.fuzzy, ["Open", "Open Window", "Reopen Window", "Alpha", "o_p_e_n", "o__p__e__n", "Zeta"]), (.words, ["Open", "Open Window", "Reopen Window", "Alpha", "Zeta"]),
            (.phrase, ["Open", "Open Window", "Reopen Window", "Alpha", "Zeta"])
        ] as [(SearchMatcher.Matching, [String])]) func ordersResultsByMatchTierAndGap(matching: SearchMatcher.Matching, titles: [String])
    {
        let matcher = SearchMatcher("open", locale: locale, matching: matching)
        expectNoDifference(matcher.ranked(catalog, candidate: \.self).map(\.title), titles)
        expectNoDifference(matcher.ranked(catalog, limit: 3, candidate: \.self).map(\.title), Array(titles.prefix(3)))
        expectNoDifference(SearchIndex(catalog, locale: locale, candidate: \.self).ranked("open", matching: matching).map(\.title), titles)
    }

    @Test(arguments: [
        ("app", "en", ["App", "app.fill", "Apple Terminal", "Plus App", "Big Apple", "Kidnapper"]), ("ntw", "en", ["New Tab Window", "Antiwar Poster"]), ("cp", "en", ["Command Palette", "Clip"]),
        ("in", "en", ["In Page", "Inside", "Domain in Use", "Pain"]), ("設定", "ja", ["設定", "設定を開く", "日本語設定"]),
        ("\u{4EAC}\u{90FD}", "ja", ["\u{53E4}\u{90FD}\u{4EAC}\u{90FD}", "\u{6771}\u{4EAC}\u{90FD}\u{5E81}"])
    ]) func ranksWordBoundariesBeforeInteriors(query: String, language: String, titles: [String]) {
        let lang = Locale(identifier: language)
        expectNoDifference(SearchMatcher(query, locale: lang).ranked(titles.reversed()) { SearchableCandidate(title: $0) }, titles)
        expectNoDifference(SearchIndex(titles.reversed(), locale: lang) { SearchableCandidate(title: $0) }.ranked(query), titles)
    }

    @Test(
        arguments: [
            ("new win", SearchMatcher.Matching.phrase, "New Window", true), ("new win", .phrase, "Window, New", false), ("new win", .words, "Window, New", true), ("nw", .words, "New Window", false),
            ("nw", .fuzzy, "New Window", true), ("ew", .words, "New", true), ("ew indow", .words, "New Window", false), ("op open", .words, "Open Op", true),
            ("open open", .words, "Open Window", false), ("open open", .words, "Open Open", true), ("app-fill", .words, "app.fill", true), ("c++", .words, "C++ Guide", true),
            ("⌘", .words, "Press ⌘", true)
        ] as [(String, SearchMatcher.Matching, String, Bool)]) func matchesByModeAndSeparators(query: String, matching: SearchMatcher.Matching, title: String, matches: Bool)
    { expectNoDifference(SearchMatcher(query, locale: locale, matching: matching).matches(title), matches) }

    @Test(arguments: [
        ("ab", "a____a_b", 5, ["a", "b"]), ("ab", "a_b a___b", 0, ["a", "b"]), ("ab", "a_b a_b", 0, ["a", "b"]), ("open", "Reopen", 2, ["open"]), ("ab", "xaab", 2, ["ab"]),
        ("win new", "New Window", 0, ["New", "Win"]), ("cafe", "  Ｃａｆé   Menu  ", 2, ["Ｃａｆé"]), ("strasse", "Straße", 0, ["Straße"]), ("cafe", "Cafe\u{301}", 0, ["Cafe\u{301}"]),
        ("ff", "ﬀ" + String(repeating: "x", count: 64), 0, ["ﬀ"]), ("cafe menu", "  Ｃａｆé   Menu  ", 2, ["Ｃａｆé   Menu"]), ("menu", "Ｃａｆé\u{3000}\tMenu", 6, ["Menu"]),
        ("open file", "Open \u{200E} File", 0, ["Open \u{200E} File"])
    ]) func emphasizesTightestAndFoldedSourceSubstrings(query: String, title: String, offset: Int, parts: [String]) {
        let match = SearchMatcher(query, locale: locale).match(SearchableCandidate(title: title))
        expectNoDifference(emphasized(title, match?.title), parts)
        expectNoDifference(match?.title.first?.lowerBound, title.index(title.startIndex, offsetBy: offset))
    }

    @Test(
        arguments: [
            ("ab", "a____a_b", nil), ("ab", "xaab", nil), ("win new", "New Window", ["New", "Win"]), ("cafe", "  Ｃａｆé   Menu  ", ["Ｃａｆé"]), ("strasse", "Straße", ["Straße"]),
            ("cafe", "Cafe\u{301}", ["Cafe\u{301}"])
        ] as [(String, String, [String]?)]) func subtitlesMatchWordStartsWithoutFuzzyTitleFallback(query: String, subtitle: String, expected: [String]?)
    {
        let match = SearchMatcher(query, locale: locale).match(SearchableCandidate(title: "Editor", subtitle: subtitle))
        expectNoDifference(emphasized(subtitle, match?.subtitle), expected)
    }

    @Test(arguments: [
        ("cafe menu", "  Ｃａｆé   Menu  ", "Ｃａｆé   Menu"), ("ff", "ﬀile", "ﬀ"), ("menu", "First\n\u{301}line of menu", "menu"), ("open file", "Open \u{200E} File", "Open \u{200E} File"),
        ("שלום", "שָׁלוֹם", "שָׁלוֹם"), ("محمد", "مُحَمَّد", "مُحَمَّد")
    ]) func highlightsTheSourcePhraseInASubtitle(query: String, subtitle: String, expected: String) {
        let candidate = SearchableCandidate(title: "Editor", subtitle: subtitle)
        let match = SearchMatcher(query, locale: locale, matching: .phrase).match(candidate)
        expectNoDifference(emphasized(subtitle, match?.subtitle), [expected])
        expectNoDifference(SearchIndex([candidate], locale: locale, candidate: \.self).ranked(query, matching: .phrase), [candidate])
    }

    @Test(arguments: [("é", "ae\u{301}a", true), ("e\u{301}", "aéa", true), ("e", "e\u{301}", false), ("x", "x\u{302}", false), ("x", "x\u{302}ax", true)]) func keepsMarksWithoutFolding(
        query: String, title: String, matches: Bool
    ) {
        let index = SearchIndex([title], locale: locale, folding: []) { SearchableCandidate(title: $0) }
        expectNoDifference(index.ranked(query, matching: .phrase), matches ? [title] : [])
        expectNoDifference(SearchMatcher(query, locale: locale, matching: .phrase, folding: []).matches(title), matches)
    }

    @Test(
        arguments: [
            ("\u{645}\u{62D}\u{645}\u{62F}", "\u{645}\u{64F}\u{62D}\u{64E}\u{645}\u{651}\u{64E}\u{62F}", "ar", true),
            ("\u{645}\u{6CC}\u{62E}\u{648}\u{627}\u{647}\u{645}", "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}", "fa", true),
            ("\u{30AC}\u{30A4}\u{30C9}", "\u{FF76}\u{FF9E}\u{FF72}\u{FF84}\u{FF9E}", "ja", true), ("install", "Install Update", "tr", true), ("שלום", "שָׁלוֹם", "he", true), ("❤", "❤️", "en", true),
            ("🇸🇸", "🇺🇸🇸🇸", "en", true), ("\u{E01}\u{E34}\u{E19}", "\u{E01}\u{E31}\u{E19}", "th", false)
        ] as [(String, String, String, Bool)]) func readsPastMarksAndWidthsByScript(query: String, title: String, language: String, matches: Bool)
    { expectNoDifference(SearchMatcher(query, locale: Locale(identifier: language), matching: .phrase).matches(title), matches) }

    @Test(arguments: [(.max, ["Open", "Reopen"]), (10_000_000_000, ["Open", "Reopen"]), (.min, [])] as [(Int, [String])]) func listsNoMoreRowsThanAnyLimit(limit: Int, titles: [String]) {
        let listed = ["", "open"].map { query in SearchMatcher(query, locale: locale).ranked(["Open", "Reopen"], limit: limit) { SearchableCandidate(title: $0) } }
        expectNoDifference(listed, [titles, titles])
    }

    @Test(arguments: [["가 beta", "\u{1100}\u{200B}\u{1161} beta"], ["\u{1100}\u{200B}\u{1161} beta", "가 beta"]]) func preservesEachSpellingInEncounterOrder(rows: [String]) {
        let matcher = SearchMatcher("beta 가", locale: locale, matching: .words)
        let expected = rows.map { Array($0.utf8) }
        let candidates = rows.map { SearchableCandidate(title: $0) }
        let indexed = SearchIndex(candidates, locale: locale, candidate: \.self)
        expectNoDifference(matcher.ranked(candidates, candidate: \.self).map { Array($0.title.utf8) }, expected)
        expectNoDifference(indexed.ranked("beta 가", matching: .words).map { Array($0.title.utf8) }, expected)
    }

    @Test(arguments: [("가 beta", [0..<3, 4..<8]), ("\u{1100}\u{200B}\u{1161} beta", [0..<3, 6..<9, 10..<14])]) func emphasizesTheOriginalBytesInEachField(text: String, expected: [Range<Int>]) throws {
        let matcher = SearchMatcher("beta 가", locale: locale, matching: .words)
        let title = try #require(matcher.match(SearchableCandidate(title: text)))
        let subtitle = try #require(matcher.match(SearchableCandidate(title: "Other", subtitle: text)))
        [title.title, subtitle.subtitle].forEach { spans in
            expectNoDifference(spans.map { text.utf8.distance(from: text.startIndex, to: $0.lowerBound)..<text.utf8.distance(from: text.startIndex, to: $0.upperBound) }, expected)
        }
    }

    @Test func eachRepeatedTermNeedsItsOwnKeywordAndLeavesNoVisibleSpan() throws {
        let matcher = SearchMatcher("open open", locale: locale, matching: .words)
        let match = try #require(matcher.match(SearchableCandidate(title: "Window", keywords: ["open", "open"])))
        #expect(match.title.isEmpty)
        #expect(match.subtitle.isEmpty)
        #expect(matcher.match(SearchableCandidate(title: "Window", keywords: ["open"])) == nil)
        let subtitle = "Open Window"
        let spread = try #require(matcher.match(SearchableCandidate(title: "Window", keywords: ["open"], subtitle: subtitle)))
        #expect(spread.title.isEmpty)
        expectNoDifference(emphasized(subtitle, spread.subtitle), ["Open"])
    }

    @Test func boundsSelectionInASinglePass() {
        let rows = (1...5).map { (id: $0, title: "Open A") } + [(id: 6, title: "Open")]
        let open = SearchMatcher("open", locale: locale)
        expectNoDifference(open.ranked(AnySequence { rows.makeIterator() }, limit: 2) { SearchableCandidate(title: $0.title) }.map(\.id), [6, 1])
        expectNoDifference(open.ranked(AnySequence { rows.makeIterator() }, limit: 2) { $0.id == 6 ? nil : SearchableCandidate(title: $0.title) }.map(\.id), [1, 2])
        let selected = SearchMatcher.select(1...6, limit: 2) { [3.0, 5.0, 4.0, 6.0, 1.0, 2.0][$0 - 1] }
        expectNoDifference(selected.entries, [5, 6])
        #expect(selected.count == 6)
        var reads = 0
        let counted = AnySequence {
            var iterator = rows.makeIterator()
            return AnyIterator {
                reads += 1
                return iterator.next()
            }
        }
        expectNoDifference(open.ranked(counted, limit: 0) { SearchableCandidate(title: $0.title) }.map(\.id), [])
        expectNoDifference(open.ranked(counted, limit: .min) { SearchableCandidate(title: $0.title) }.map(\.id), [])
        expectNoDifference(reads, 0)
        expectNoDifference(SearchMatcher(" ", locale: locale).ranked(counted, limit: 2) { SearchableCandidate(title: $0.title) }.map(\.id), [1, 2])
        expectNoDifference(reads, 2)
    }
}

struct SearchIndexTests {
    @Test func findsWhatAMatcherFindsInItsOrder() async {
        let text = Gen.element(of: ["a", "B", "1", " ", ".", "\u{E9}", "e\u{301}", "ｂ", "+"]).array(of: 0...6).map { parts in parts.compactMap(\.self).joined() }
        let candidate = zip(text, text.array(of: 0...2), text).map { title, keywords, subtitle in SearchableCandidate(title: title, keywords: keywords, subtitle: subtitle) }
        await propertyCheck(
            input: candidate.array(of: 0...8), text, Gen.element(of: [[], [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]] as [String.CompareOptions]),
            Gen.element(of: [nil, 0, 2, 5] as [Int?]),
            perform: { candidates, query, folding, limit in
                let (folding, limit) = (folding ?? [], limit.flatMap(\.self))
                let rows = Array((candidates + candidates.prefix(2)).enumerated())
                let keep: ((offset: Int, element: SearchableCandidate)) -> Bool = { $0.offset % 3 != 1 }
                let index = SearchIndex(rows, locale: locale, folding: folding, candidate: \.element)
                [SearchMatcher.Matching.phrase, .words, .fuzzy].forEach { matching in
                    let direct = SearchMatcher(query, locale: locale, matching: matching, folding: folding).ranked(rows, limit: limit) { keep($0) ? $0.element : nil }.map(\.offset)
                    let indexed = index.ranked(query, matching: matching, limit: limit, where: keep).map(\.offset)
                    expectNoDifference(indexed, direct)
                    let expected = rows.filter { shows(query, in: $0.element, matching: matching, folding: folding) }.map(\.offset)
                    expectNoDifference(index.ranked(query, matching: matching).map(\.offset).sorted(), expected)
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func rejectsIncompatibleLocaleOrFoldingBeforeInclusionAndHonorsTurkishCase() {
        #expect(Locale.autoupdatingCurrent.fixedForSearch != .autoupdatingCurrent)
        let turkish = Locale(identifier: "tr_TR")
        let index = SearchIndex(["I", "İ"], locale: turkish, folding: [.caseInsensitive]) { SearchableCandidate(title: $0) }
        var called = 0
        let countCall: (String) -> Bool = { _ in
            called += 1
            return true
        }
        #expect(index.ranked(SearchMatcher("i", locale: locale, folding: [.caseInsensitive]), where: countCall) == nil)
        #expect(index.ranked(SearchMatcher("i", locale: turkish, folding: [.caseInsensitive, .diacriticInsensitive]), where: countCall) == nil)
        #expect(called == 0)
        expectNoDifference(index.ranked(SearchMatcher("i", locale: turkish, folding: [.caseInsensitive])), ["İ"])
        expectNoDifference(SearchIndex(["I"], locale: turkish, folding: [.caseInsensitive]) { SearchableCandidate(title: $0) }.ranked("i"), [])
    }

    @Test(arguments: [[0, 0], [1], [1, 2, 3], [1, .nan], [.infinity, 1]] as [[Double]]) func rejectsVectorsWithoutAFiniteDirectionOfTheRequestedSize(vector: [Double]) {
        #expect(SearchMeaning<String>.direction(vector, dimension: 2) == nil)
    }

    @Test(arguments: [Double.leastNonzeroMagnitude, Double.greatestFiniteMagnitude]) func normalizesBothExtremesAndAcceptsAnIdenticalDiagonalAtZero(magnitude: Double) throws {
        expectNoDifference(SearchMeaning<String>.direction([magnitude, 0], dimension: 2), [1, 0])
        let diagonal = try #require(SearchMeaning<String>.direction([magnitude, magnitude], dimension: 2))
        expectNoDifference(SearchMeaning<String>.separation(of: diagonal, from: diagonal, within: 0), 0)
        #expect(SearchMeaning<String>.separation(of: diagonal, from: [1], within: 2) == nil)
    }

    struct Meaning {
        private let rows = ["A", "B", "C", "D", "QX"]
        private let index: SearchIndex<String>
        private let matcher = SearchMatcher("qx", locale: locale, matching: .phrase)

        init() { index = SearchIndex(rows, locale: locale) { SearchableCandidate(title: $0) } }

        @Test(arguments: [(0.0, ["QX", "A"]), (1, ["QX", "A", "C"]), (2, ["QX", "A", "C", "D"]), (.infinity, ["QX", "A", "C", "D"]), (-1, ["QX"]), (.nan, ["QX"])] as [(Double, [String])])
        func ranksSuppliedDirectionsBehindSpelling(threshold: Double, expected: [String]) throws {
            let directions = ([[2, 0], nil, [0, 3], [-4, 0], [-4, 0]] as [[Double]?]).map { $0.flatMap { SearchMeaning<String>.direction($0, dimension: 2) } }
            let wanted = try #require(SearchMeaning<String>.direction([1, 0], dimension: 2))
            let meaning: (Int) -> Double? = { row in directions[row].flatMap { SearchMeaning<String>.separation(of: $0, from: wanted, within: threshold) } }
            expectNoDifference(index.ranked(matcher, over: rows.indices, limit: nil, where: { _ in true }, meaning: meaning), expected)
            expectNoDifference(index.ranked(matcher, over: rows.indices, limit: 1, where: { $0 != "QX" }, meaning: meaning), Array(expected.dropFirst().prefix(1)))
        }

        @Test func cancellationDuringConstructionKeepsLexicalResultsAvailable() async {
            expectNoDifference(index.ranked(matcher, over: rows.indices, limit: nil, where: { _ in true }, meaning: nil), ["QX"])
            let cancelled = Task { [index] in
                Task.cancelCurrent()
                return await SearchMeaning(index) == nil
            }
            #expect(await cancelled.value)
            expectNoDifference(index.ranked("qx"), ["QX"])
        }

        @Test func aLoadedModelPreservesSpellingAndDiscardsPartialResultsOnCancellation() async throws {
            switch await SearchMeaning(index) {
            case nil: try Test.cancel("No sentence embedding is installed for this locale")
            case let meaning?:
                let blank = await meaning.ranked("")
                let exact = await meaning.ranked("qx", limit: 1)
                let lexical = await meaning.ranked("qx", within: -1)
                expectNoDifference([blank, exact, lexical], [rows, ["QX"], ["QX"]])
                let visited = Recorded<String>()
                let stopped = Task {
                    await meaning.ranked("") { row in
                        visited.append(row)
                        Task.cancelCurrent()
                        return true
                    }
                }
                let ranked = await stopped.value
                expectNoDifference(visited.elements, ["A"])
                expectNoDifference(ranked, [])
            }
        }
    }
}
