internal import CustomDump
internal import Foundation
internal import Search
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let locale = Locale(identifier: "en_US_POSIX")

private let catalog: [SearchableCandidate] = [
    .init(title: "Zeta", subtitle: "Run open window"), .init(title: "Alpha", keywords: ["open"]), .init(title: "o__p__e__n"), .init(title: "o_p_e_n"), .init(title: "n"), .init(title: "Reopen Window"),
    .init(title: "Open Window"), .init(title: "Open"), .init(title: "Unrelated")
]

private func emphasized(_ text: String, _ ranges: [Range<String.Index>]?) -> [String]? { ranges.map { ranges in ranges.map { range in String(text[range]) } } }

// --- [TESTS] ---------------------------------------------------------------------------

struct SearchTests {
    @Test(
        arguments: [
            (.fuzzy, ["Open", "Open Window", "Reopen Window", "o_p_e_n", "o__p__e__n", "Alpha", "Zeta"]), (.words, ["Open", "Open Window", "Reopen Window", "Alpha", "Zeta"]),
            (.phrase, ["Open", "Open Window", "Reopen Window", "Alpha", "Zeta"])
        ] as [(SearchMatcher.Matching, [String])]) func ordersResultsByMatchTierAndGap(matching: SearchMatcher.Matching, titles: [String])
    {
        let matcher = SearchMatcher("open", locale: locale, matching: matching)
        expectNoDifference(matcher.ranked(catalog, candidate: \.self).map(\.title), titles)
        expectNoDifference(matcher.ranked(catalog, limit: 3, candidate: \.self).map(\.title), Array(titles.prefix(3)))
        expectNoDifference(matcher.rankedMatches(catalog, limit: 3, candidate: \.self).map(\.entry.title), Array(titles.prefix(3)))
    }

    @Test(
        arguments: [
            ("new win", .phrase, "New Window", true), ("new win", .phrase, "Window, New", false), ("new win", .words, "Window, New", true), ("nw", .words, "New Window", false),
            ("nw", .fuzzy, "New Window", true), ("ew", .words, "New", true), ("ew indow", .words, "New Window", false), ("open open", .words, "Open Window", false),
            ("open open", .words, "Open Open", true)
        ] as [(String, SearchMatcher.Matching, String, Bool)]) func matchesByItsMode(query: String, matching: SearchMatcher.Matching, title: String, matches: Bool)
    { expectNoDifference(SearchMatcher(query, locale: locale, matching: matching).score(title: title) != nil, matches) }

    @Test(arguments: [("ab", "a____a_b", 5, ["a", "b"]), ("ab", "a_b a___b", 0, ["a", "b"]), ("ab", "xaab", 2, ["ab"]), ("open", "Reopen", 2, ["open"]), ("win new", "New Window", 0, ["New", "Win"])])
    func emphasizesTheTightestMatch(query: String, title: String, offset: Int, parts: [String]) {
        let match = SearchMatcher(query, locale: locale).match(SearchableCandidate(title: title))
        expectNoDifference(emphasized(title, match?.title), parts)
        expectNoDifference(match?.title.first?.lowerBound, title.index(title.startIndex, offsetBy: offset))
    }

    @Test func ranksATighterWindowFirst() throws {
        let matcher = SearchMatcher("ab", locale: locale)
        #expect(try #require(matcher.score(title: "a____a_b")) < #require(matcher.score(title: "a____b")))
    }

    @Test(arguments: [
        ("cafe", "  Ｃａｆé   Menu  ", ["Ｃａｆé"]), ("cafe menu", "  Ｃａｆé   Menu  ", ["Ｃａｆé   Menu"]), ("ff", "ﬀ" + String(repeating: "x", count: 64), ["ﬀ"]), ("menu", "Ｃａｆé\u{3000}\tMenu", ["Menu"])
    ]) func emphasizesTheSourceOfFoldedText(query: String, title: String, parts: [String]) {
        expectNoDifference(emphasized(title, SearchMatcher(query, locale: locale).match(SearchableCandidate(title: title))?.title), parts)
    }

    @Test func spreadsItsWordsOverTitleKeywordsAndSubtitle() {
        let matcher = SearchMatcher("new win tab", locale: locale)
        let match = matcher.match(SearchableCandidate(title: "New Editor", keywords: ["tabbed"], subtitle: "Open Window"))
        expectNoDifference(emphasized("New Editor", match?.title), ["New"])
        expectNoDifference(emphasized("Open Window", match?.subtitle), ["Win"])
        expectNoDifference(matcher.match(SearchableCandidate(title: "New Editor", subtitle: "Open Window")), nil)
    }

    @Test func matchesEverythingForABlankQuery() {
        let empty = SearchMatcher("   ", locale: locale)
        #expect(empty.isEmpty)
        expectNoDifference(empty.score(title: "Anything"), 0)
        expectNoDifference(empty.match(SearchableCandidate(title: "Anything"))?.title, [])
    }

    @Test(arguments: [nil, 0, -1, 1, 2, 4, 100] as [Int?]) func ranksFiniteScoresStablyWithOrWithoutALimit(limit: Int?) {
        let entries = ["nan", "worst", "first", "ignored", "second", "best", "inf", "negativeInf", "third"]
        let expected = ["best", "first", "second", "third", "worst"]
        var visited: [String] = []
        let ranked = SearchMatcher.ranked(entries, limit: limit) { item in
            visited.append(item)
            return switch item {
            case "nan": .nan
            case "inf": .infinity
            case "negativeInf": -.infinity
            case "ignored": nil
            case "worst": 5.0
            case "best": -1.0
            default: 1.0
            }
        }
        expectNoDifference(ranked, Array(expected.prefix(max(0, limit ?? expected.count))))
        expectNoDifference(visited, (limit ?? 1) > 0 ? entries : [])
    }
}
