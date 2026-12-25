internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct RecentSearchesTests {
    @Test func aRepeatedSearchComesFirstOnce() {
        var recents = RecentSearches()
        ["invoice", "tax", " Invoice "].forEach { search in recents.record(search, limit: 10) }
        expectNoDifference(recents.searches, ["Invoice", "tax"])
    }

    @Test func theOldestSearchGivesWayAndABlankOneIsNotKept() {
        var recents = RecentSearches()
        ["one", "two", "  ", "three"].forEach { search in recents.record(search, limit: 2) }
        expectNoDifference(recents.searches, ["three", "two"])
    }

    @Test func storedSearchesReadBackInTheirOrder() throws {
        var recents = RecentSearches()
        ["tax", "a pasted\nline", "Müller, 2026"].forEach { search in recents.record(search, limit: 10) }
        expectNoDifference(RecentSearches(rawValue: recents.rawValue).searches, ["Müller, 2026", "a pasted line", "tax"])
        expectNoDifference(try JSONDecoder().decode(RecentSearches.self, from: JSONEncoder().encode(recents)), recents)
        recents.clear()
        expectNoDifference(RecentSearches(rawValue: recents.rawValue), RecentSearches())
    }
}
