internal import CustomDump
internal import Encoding
internal import Foundation
internal import Search
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let missDescriptionCases: [(SearchError.Reason, String?, [String], String)] = [
    (.missing, "9", [], "No window matching 9"), (.missing, "9", ["a"], "No window matching 9, candidates: a"), (.missing, "  ", [], "No window"),
    (.missing, "  win  ", ["Window 1"], "No window matching win, nearest: Window 1"), (.missing, nil, [], "No window"), (.missing, nil, ["a"], "No window, candidates: a"),
    (.ambiguous, nil, ["#7", "#8"], "More than one window, candidates: #7 and #8"), (.ambiguous, "win", ["Window 1", "Window 2"], "More than one window matching win, nearest: Window 1 and Window 2"),
    (.ambiguous, "win", ["a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9"], "More than one window matching win, none of 9 candidates is near"),
    (.missing, "win", ["dialog", "Window 1", "window 2"], "No window matching win, nearest: Window 1 and window 2"),
    (.missing, "x", ["x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10"], "No window matching x, nearest: x1, x2, x3, x4, x5, x6, x7, x8, and 2 more"),
    (.missing, "x", ["x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8"], "No window matching x, nearest: x1, x2, x3, x4, x5, x6, x7, and x8"),
    (.missing, "9", ["a", "b", "c", "d", "e", "f", "g", "h"], "No window matching 9, candidates: a, b, c, d, e, f, g, and h"),
    (.missing, "9", ["a", "b", "c", "d", "e", "f", "g", "h", "i"], "No window matching 9, none of 9 candidates is near"),
    (.missing, "Preferances", ["Export", "Preferences"], "No window matching Preferances, nearest: Preferences"),
    (.missing, "Wnidow", ["Dialog", "windows", "Window", "Panel"], "No window matching Wnidow, nearest: Window and windows")
]

// --- [TESTS] ---------------------------------------------------------------------------

struct SearchErrorTests {
    @Test func encodesItsReasonAndMessage() throws {
        let encoder = JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes])
        let error = SearchError(subject: "window", reason: .ambiguous, candidates: ["one", "two"])
        expectNoDifference(
            String(decoding: try encoder.encode(error), as: UTF8.self),
            #"{"_tag":"SearchError","candidates":["one","two"],"message":"More than one window, candidates: one and two","reason":{"_tag":"Ambiguous"},"subject":"window"}"#)
    }

    @Test(
        arguments: [
            ([7], "7", ["c"], .success(7)), ([], "9", ["a", "b"], .failure(SearchError(subject: "window", reason: .missing, query: "9", candidates: ["a", "b"]))),
            ([7, 8], nil, ["c"], .failure(SearchError(subject: "window", reason: .ambiguous, query: nil, candidates: ["#7", "#8"])))
        ] as [([Int], String?, [String], Result<Int, SearchError>)]) func singlesOutOneMatch(matches: [Int], query: String?, candidates: [String], expected: Result<Int, SearchError>)
    { expectNoDifference(SearchError.single(matches, subject: "window", query: query, candidates: candidates, named: { match in "#\(match)" }), expected) }

    @Test(arguments: missDescriptionCases) func describesTheMissFromItsQueryAndCandidates(reason: SearchError.Reason, query: String?, candidates: [String], expected: String) {
        expectNoDifference(SearchError(subject: "window", reason: reason, query: query, candidates: candidates).errorDescription, expected)
    }

    @Test func listsAsManyCandidatesAsItsHolderAllows() {
        var refusal = SearchError(subject: "window", candidates: ["a", "b", "c"])
        refusal.candidateLimit = 2
        expectNoDifference(refusal.errorDescription, "No window, candidates: a, b, and 1 more")
        refusal.candidateLimit = -1
        expectNoDifference(refusal.errorDescription, "No window, candidates: 3 more")
    }
}
