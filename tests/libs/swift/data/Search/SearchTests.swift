internal import CustomDump
internal import Foundation
internal import Search
internal import Testing

// --- [MODELS] --------------------------------------------------------------------------

private struct Entry: Equatable {
    let title: String
    let keywords: [String]
    let subtitle: String?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SearchTests {
    @Test
    func ordersResultsByMatchTierAndGap() {
        let entries = [
            Entry(title: "Zeta", keywords: [], subtitle: "Run open window"),
            Entry(title: "Alpha", keywords: ["open"], subtitle: nil),
            Entry(title: "o__p__e__n", keywords: [], subtitle: nil),
            Entry(title: "o_p_e_n", keywords: [], subtitle: nil),
            Entry(title: "n", keywords: [], subtitle: nil),
            Entry(title: "Reopen Window", keywords: [], subtitle: nil),
            Entry(title: "Open Window", keywords: [], subtitle: nil),
            Entry(title: "Open", keywords: [], subtitle: nil),
            Entry(title: "Unrelated", keywords: [], subtitle: nil),
        ]
        let matcher = SearchMatcher("open", locale: Locale(identifier: "en_US_POSIX"))
        let ranked = matcher.ranked(entries) { entry in (entry.title, entry.keywords, entry.subtitle) }
        expectNoDifference(
            ranked.map(\.title),
            ["Open", "Open Window", "Reopen Window", "o_p_e_n", "o__p__e__n", "Alpha", "Zeta"],
        )

        let limited = matcher.ranked(entries, limit: 3) { entry in (entry.title, entry.keywords, entry.subtitle) }
        expectNoDifference(limited.map(\.title), ["Open", "Open Window", "Reopen Window"])
    }

    @Test
    func selectsMinimalWindowsForRepeatedLettersAndRequiresDistinctOccurrencesForRepeatedTokens() throws {
        let repeatedLetters = SearchMatcher("ab", locale: Locale(identifier: "en_US_POSIX"))
        let longGap = try #require(repeatedLetters.score(title: "a____b"))
        let tightWindow = try #require(repeatedLetters.score(title: "a____a_b"))
        #expect(tightWindow < longGap)
        let windowTitle = "a____a_b"
        let highlighted = repeatedLetters.emphasis(title: windowTitle)
        expectNoDifference(highlighted.title.map { range in String(windowTitle[range]) }, ["a", "b"])
        expectNoDifference(highlighted.title.first?.lowerBound, windowTitle.index(windowTitle.startIndex, offsetBy: 5))

        let repeatedTokens = SearchMatcher("open open", locale: Locale(identifier: "en_US_POSIX"))
        expectNoDifference(repeatedTokens.score(title: "Open Window") != nil, false)
        expectNoDifference(repeatedTokens.score(title: "Open Open") != nil, true)
        expectNoDifference(repeatedTokens.score(title: "Close", keywords: ["open"], subtitle: nil) != nil, false)
        expectNoDifference(repeatedTokens.score(title: "Open Window", keywords: ["open"], subtitle: nil) != nil, true)
    }

    @Test
    func foldsCaseDiacriticsWidthAndExpansionAndMapsMixedTitleAndSubtitleEmphasis() {
        let matcher = SearchMatcher("cafe", locale: Locale(identifier: "en_US_POSIX"))
        let title = "  Ｃａｆé   Menu  "
        let highlighted = matcher.emphasis(title: title, keywords: [], subtitle: nil)
        expectNoDifference(highlighted.title.map { range in String(title[range]) }, ["Ｃａｆé"])
        let phrase = SearchMatcher("cafe menu", locale: Locale(identifier: "en_US_POSIX"))
        expectNoDifference(phrase.emphasis(title: title).title.map { range in String(title[range]) }, ["Ｃａｆé   Menu"])

        let ligature = SearchMatcher("ff", locale: Locale(identifier: "en_US_POSIX"))
        let expandedTitle = "ﬀ" + String(repeating: "x", count: 64)
        let expanded = ligature.emphasis(title: expandedTitle)
        expectNoDifference(expanded.title.map { range in String(expandedTitle[range]) }, ["ﬀ"])

        let mixed = SearchMatcher("new win tab", locale: Locale(identifier: "en_US_POSIX"))
        let mixedTitle = "New Editor"
        let mixedSubtitle = "Open Window"
        let mixedEmphasis = mixed.emphasis(title: mixedTitle, keywords: ["tabbed"], subtitle: mixedSubtitle)
        expectNoDifference(mixedEmphasis.title.map { range in String(mixedTitle[range]) }, ["New"])
        expectNoDifference(mixedEmphasis.subtitle.map { range in String(mixedSubtitle[range]) }, ["Win"])
    }

    @Test
    func handlesEmptyQuery() {
        let empty = SearchMatcher("   ", locale: Locale(identifier: "en_US_POSIX"))
        #expect(empty.isEmpty)
        expectNoDifference(empty.score(title: "Anything"), 0)
        expectNoDifference(empty.emphasis(title: "Anything").title, [])
    }

    @Test(arguments: [nil, 0, -1, 1, 2, 4, 100] as [Int?])
    func ranksFiniteScoresStablyWithOrWithoutALimit(limit: Int?) {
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
