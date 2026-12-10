import CustomDump
import Foundation
import Search
import Testing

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
    func selectsMinimalWindowsForRepeatedLettersAndRequiresDistinctOccurrencesForRepeatedTokens() {
        let repeatedLetters = SearchMatcher("ab", locale: Locale(identifier: "en_US_POSIX"))
        let longGap = repeatedLetters.score(title: "a____b")
        let tightWindow = repeatedLetters.score(title: "a____a_b")
        #expect(tightWindow != nil && longGap != nil)
        if let tightWindow, let longGap {
            #expect(tightWindow < longGap)
        }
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
    func handlesEmptyQueryLimitZeroOrdinalTieBreakingAndNonFiniteScores() {
        let empty = SearchMatcher("   ", locale: Locale(identifier: "en_US_POSIX"))
        #expect(empty.isEmpty)
        expectNoDifference(empty.score(title: "Anything"), 0)
        expectNoDifference(empty.emphasis(title: "Anything").title, [])

        expectNoDifference(SearchRanking.ranked(["a", "b"], limit: 0) { _ in 1.0 }, [])
        expectNoDifference(SearchRanking.ranked(["first", "second", "third"]) { _ in 1.0 }, ["first", "second", "third"])
        expectNoDifference(SearchRanking.ranked(["first", "second", "third"], limit: 2) { _ in 1.0 }, ["first", "second"])
        expectNoDifference(
            SearchRanking.ranked(["nan", "ok", "inf"]) { item in
                switch item {
                    case "nan": .nan
                    case "inf": .infinity
                    default: 1.0
                }
            },
            ["ok"],
        )
    }
}
