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
    var starts = ([title] + others).flatMap(words)
    let inWords = wanted.sorted { first, second in first.count > second.count }.allSatisfy { word in starts.firstIndex { $0.hasPrefix(word) }.map { starts.remove(at: $0) } != nil }
    var rest = title[...]
    let inLetters = wanted.joined().allSatisfy { letter in
        rest.firstIndex(of: letter).map { index in
            rest = rest[title.index(after: index)...]
            return true
        } ?? false
    }
    return inPhrase || (!wanted.isEmpty && matching != .phrase && (inWords || (matching == .fuzzy && inLetters)))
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
        ("app", "en", ["App", "app.fill", "Apple Terminal", "Plus App", "Big Apple", "Kidnapper"]), ("ntw", "en", ["New Tab Window", "Antiwar Poster"]), ("設定", "ja", ["設定", "設定を開く", "日本語設定"]),
        ("\u{4EAC}\u{90FD}", "ja", ["\u{53E4}\u{90FD}\u{4EAC}\u{90FD}", "\u{6771}\u{4EAC}\u{90FD}\u{5E81}"])
    ]) func ranksWordBoundariesBeforeInteriors(query: String, language: String, titles: [String]) {
        let lang = Locale(identifier: language)
        expectNoDifference(SearchMatcher(query, locale: lang).ranked(titles.reversed()) { SearchableCandidate(title: $0) }, titles)
        expectNoDifference(SearchIndex(titles.reversed(), locale: lang) { SearchableCandidate(title: $0) }.ranked(query), titles)
    }

    @Test(
        arguments: [
            ("new win", SearchMatcher.Matching.phrase, "New Window", true), ("new win", .phrase, "Window, New", false), ("new win", .words, "Window, New", true), ("nw", .words, "New Window", false),
            ("nw", .fuzzy, "New Window", true), ("open open", .words, "Open Window", false), ("open open", .words, "Open Open", true), ("app-fill", .words, "app.fill", true),
            ("c++", .words, "C++ Guide", true), ("⌘", .words, "Press ⌘", true)
        ] as [(String, SearchMatcher.Matching, String, Bool)]) func matchesByModeAndSeparators(query: String, matching: SearchMatcher.Matching, title: String, matches: Bool)
    { expectNoDifference(SearchMatcher(query, locale: locale, matching: matching).matches(title), matches) }

    @Test(arguments: [
        ("ab", "a____a_b", 5, ["a", "b"]), ("ab", "xaab", 2, ["ab"]), ("win new", "New Window", 0, ["New", "Win"]), ("cafe", "  Ｃａｆé   Menu  ", 2, ["Ｃａｆé"]), ("strasse", "Straße", 0, ["Straße"]),
        ("cafe", "Cafe\u{301}", 0, ["Cafe\u{301}"])
    ]) func emphasizesTightestAndFoldedSourceSubstrings(query: String, title: String, offset: Int, parts: [String]) {
        let match = SearchMatcher(query, locale: locale).match(SearchableCandidate(title: title))
        expectNoDifference(emphasized(title, match?.title), parts)
        expectNoDifference(match?.title.first?.lowerBound, title.index(title.startIndex, offsetBy: offset))
        expectNoDifference(emphasized(title, SearchMatcher(query, locale: locale).match(SearchableCandidate(title: "Editor", subtitle: title))?.subtitle), parts)
    }

    @Test(
        arguments: [
            ("\u{645}\u{62D}\u{645}\u{62F}", "\u{645}\u{64F}\u{62D}\u{64E}\u{645}\u{651}\u{64E}\u{62F}", "ar", true),
            ("\u{645}\u{6CC}\u{62E}\u{648}\u{627}\u{647}\u{645}", "\u{645}\u{6CC}\u{200C}\u{62E}\u{648}\u{627}\u{647}\u{645}", "fa", true),
            ("\u{30AC}\u{30A4}\u{30C9}", "\u{FF76}\u{FF9E}\u{FF72}\u{FF84}\u{FF9E}", "ja", true), ("install", "Install Update", "tr", true),
            ("\u{E01}\u{E34}\u{E19}", "\u{E01}\u{E31}\u{E19}", "th", false)
        ] as [(String, String, String, Bool)]) func readsPastMarksAndWidthsByScript(query: String, title: String, language: String, matches: Bool)
    { expectNoDifference(SearchMatcher(query, locale: Locale(identifier: language), matching: .phrase).matches(title), matches) }

    @Test(arguments: [(.max, ["Open", "Reopen"]), (10_000_000_000, ["Open", "Reopen"]), (.min, [])] as [(Int, [String])]) func listsNoMoreRowsThanAnyLimit(limit: Int, titles: [String]) {
        let listed = ["", "open"].map { query in SearchMatcher(query, locale: locale).ranked(["Open", "Reopen"], limit: limit) { SearchableCandidate(title: $0) } }
        expectNoDifference(listed, [titles, titles])
    }

    @Test func preservesCanonicalWordStartsRepeatedKeywordsAndBoundedSinglePass() throws {
        let (precomposed, decomposed) = ("가 beta", "\u{1100}\u{200B}\u{1161} beta")
        [[(1, precomposed), (2, decomposed)], [(2, decomposed), (1, precomposed)]].forEach { rows in
            let indexed = SearchIndex(rows, locale: locale) { SearchableCandidate(title: $0.1) }.ranked("beta 가", matching: .words)
            expectNoDifference(indexed.map { Array($0.1.utf8) }, rows.map { Array($0.1.utf8) })
        }
        let matcher = SearchMatcher("beta 가", locale: locale, matching: .words)
        func offsets(in text: String, spans: [Range<String.Index>]) -> [Range<Int>] {
            spans.map { text.utf8.distance(from: text.startIndex, to: $0.lowerBound)..<text.utf8.distance(from: text.startIndex, to: $0.upperBound) }
        }
        expectNoDifference(offsets(in: precomposed, spans: try #require(matcher.match(SearchableCandidate(title: precomposed))).title), [0..<3, 4..<8])
        expectNoDifference(offsets(in: decomposed, spans: try #require(matcher.match(SearchableCandidate(title: "Other", subtitle: decomposed))).subtitle), [0..<3, 6..<9, 10..<14])
        #expect(SearchMatcher("open open", locale: locale, matching: .words).match(SearchableCandidate(title: "Window", keywords: ["open", "open"])) != nil)
        #expect(SearchMatcher("open open", locale: locale, matching: .words).match(SearchableCandidate(title: "Window", keywords: ["open"])) == nil)

        let rows = (1...5).map { (id: $0, title: "Open A") } + [(id: 6, title: "Open")]
        let open = SearchMatcher("open", locale: locale)
        expectNoDifference(open.ranked(AnySequence { rows.makeIterator() }, limit: 2) { SearchableCandidate(title: $0.title) }.map(\.id), [6, 1])
        expectNoDifference(open.ranked(AnySequence { rows.makeIterator() }, limit: 2) { $0.id == 6 ? nil : SearchableCandidate(title: $0.title) }.map(\.id), [1, 2])
        let selected = SearchMatcher.select(1...6, limit: 2) { [3.0, 5.0, 4.0, 6.0, 1.0, 2.0][$0 - 1] }
        expectNoDifference([selected.entries, [selected.count]], [[5, 6], [6]])
        var reads = 0
        let counted = AnySequence {
            var iterator = rows.makeIterator()
            return AnyIterator {
                reads += 1
                return iterator.next()
            }
        }
        expectNoDifference(open.ranked(counted, limit: 0) { SearchableCandidate(title: $0.title) }.map(\.id), [])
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
                [SearchMatcher.Matching.phrase, .words, .fuzzy].forEach { matching in
                    let direct = SearchMatcher(query, locale: locale, matching: matching, folding: folding).ranked(rows, limit: limit) { keep($0) ? $0.element : nil }.map(\.offset)
                    let indexed = SearchIndex(rows, locale: locale, folding: folding, candidate: \.element).ranked(query, matching: matching, limit: limit, where: keep).map(\.offset)
                    expectNoDifference(indexed, direct)
                    let unlimited = SearchIndex(candidates, locale: locale, folding: folding, candidate: \.self).ranked(query, matching: matching)
                    expectNoDifference(unlimited.isEmpty, !candidates.contains { shows(query, in: $0, matching: matching, folding: folding) })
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

    @Test func ranksSuppliedDirectionsBehindSpellingAndHandlesCancellation() async throws {
        let rows = ["A", "B", "C", "D", "QX"]
        let directions = ([[2, 0], nil, [0, 3], [-4, 0], [-4, 0]] as [[Double]?]).map { $0.flatMap { SearchMeaning<String>.direction($0, dimension: 2) } }
        let wanted = try #require(SearchMeaning<String>.direction([1, 0], dimension: 2))
        let index = SearchIndex(rows, locale: locale) { SearchableCandidate(title: $0) }
        let matcher = SearchMatcher("qx", locale: locale, matching: .phrase)

        func rank(within threshold: Double, limit: Int? = nil, query: [Double]? = wanted, where include: (String) -> Bool = { _ in true }) -> [String] {
            let meaning: ((Int) -> Double?)? =
                threshold >= 0 ? { row in directions[row].flatMap { stated in query.flatMap { SearchMeaning<String>.separation(of: stated, from: $0, within: threshold) } } } : nil
            return index.ranked(matcher, over: rows.indices, limit: limit, where: include, meaning: meaning)
        }

        expectNoDifference(rank(within: 1), ["QX", "A", "C"])
        expectNoDifference(rank(within: 2), ["QX", "A", "C", "D"])
        expectNoDifference(rank(within: 1, limit: 1, where: { $0 != "QX" }), ["A"])
        expectNoDifference([rank(within: 1, query: nil), rank(within: -1), rank(within: .nan)], [["QX"], ["QX"], ["QX"]])
        #expect(SearchMeaning<String>.direction([0, 0], dimension: 2) == nil && SearchMeaning<String>.direction([1, .nan], dimension: 2) == nil)
        expectNoDifference(SearchMeaning<String>.direction([Double.leastNonzeroMagnitude, 0], dimension: 2), [1, 0])

        let cancelled = Task {
            _ = await AsyncStream<Int> { _ in }.first { _ in true }
            return await SearchMeaning(index) == nil
        }
        cancelled.cancel()
        #expect(await cancelled.value)
        switch await SearchMeaning(index) {
        case nil: expectNoDifference(index.ranked("qx"), ["QX"])
        case let meaning?:
            let stopped = Task {
                await meaning.ranked("") { _ in
                    Task.cancelCurrent()
                    return true
                }
            }
            let ranked = await stopped.value
            expectNoDifference(ranked, [])
        }
    }
}
