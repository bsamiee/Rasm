internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct RecentSearchesTests {
    @Test(arguments: [
        (["invoice", "tax", " Invoice "], 10, ["Invoice", "tax"]), (["one", "two", "  ", "three"], 2, ["three", "two"]),
        (["tax", "a pasted\nline", "Müller, 2026"], 10, ["Müller, 2026", "a pasted line", "tax"])
    ]) func storedSearchesKeepTheMostRecentDistinctTerms(terms: [String], limit: Int, expected: [String]) {
        var recents = RecentSearches()
        terms.forEach { recents.record($0, limit: limit) }
        expectNoDifference(recents.searches, expected)
        expectNoDifference(RecentSearches(rawValue: recents.rawValue), recents)
        recents.clear()
        expectNoDifference(RecentSearches(rawValue: recents.rawValue), RecentSearches())
    }

    @Test func aStoredHistoryIsOneTermToALine() throws { expectNoDifference(try JSONDecoder().decode(RecentSearches.self, from: Data(#""Müller, 2026\ntax""#.utf8)).searches, ["Müller, 2026", "tax"]) }
}
