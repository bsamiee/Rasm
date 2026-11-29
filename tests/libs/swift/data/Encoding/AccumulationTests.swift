import CustomDump
import Encoding
import Foundation
import PropertyBased
import Testing

// --- [MODELS] --------------------------------------------------------------------------

struct Refusal: Error, Equatable, LocalizedError {
    let field: String

    var errorDescription: String? { "Refused \(field)" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private let rows = zip(Gen.frequency((2, Gen.always([Int]())), (1, Gen.int(in: 0...9).array(of: 1...3))), Gen.int(in: -99...99))

private func outcome(_ row: (refused: [Int], value: Int)) -> Result<Int, AggregateError<Refusal>> {
    row.refused.first.map { first in
        .failure(AggregateError(first: Refusal(field: String(first)), remaining: row.refused.dropFirst().map { field in Refusal(field: String(field)) }))
    } ?? .success(row.value)
}

private func refusals<Value>(_ result: Result<Value, AggregateError<Refusal>>) -> [String] {
    switch result {
        case .success: []
        case .failure(let error): error.errors.map(\.field)
    }
}

@Suite
struct AccumulationTests {
    @Test
    func combinesEveryFailureInArgumentOrderElseEverySuccess() async {
        await propertyCheck(input: zip(rows, rows, rows)) { first, second, third in
            let combined = AggregateError.combine(outcome(first), outcome(second), outcome(third)).map { first, second, third in [first, second, third] }
            let refused = (first.0 + second.0 + third.0).map(String.init)
            expectNoDifference(refusals(combined), refused)
            expectNoDifference(try? combined.get(), refused.isEmpty ? [first.1, second.1, third.1] : nil)
        }
    }

    @Test
    func traversesEveryElementKeepingEveryFailureInOrder() async {
        await propertyCheck(input: Gen.int(in: -50...50).array(of: 0...20)) { numbers in
            let traversed = AggregateError.traverse(numbers) { number in
                number < 0 ? .failure(AggregateError(first: Refusal(field: String(number)), remaining: [Refusal(field: "again \(number)")])) : .success(-number)
            }
            let refused = numbers.filter { number in number < 0 }.flatMap { number in [String(number), "again \(number)"] }
            expectNoDifference(refusals(traversed), refused)
            expectNoDifference(try? traversed.get(), refused.isEmpty ? numbers.map { number in -number } : nil)
        }
    }

    @Test
    func holdsAtLeastOneErrorAndBridgesEachAsUnderlying() throws {
        let errors = try #require(AggregateError([Refusal(field: "a"), Refusal(field: "b")]))
        expectNoDifference(AggregateError([Refusal]())?.errors, nil)
        expectNoDifference((errors as NSError).userInfo[NSMultipleUnderlyingErrorsKey] as? [Refusal], [Refusal(field: "a"), Refusal(field: "b")])
    }

    @Test(
        arguments: [
            ([7], "7", ["c"], .success(7)),
            ([], "9", ["a", "b"], .failure(Unmatched(subject: "window", query: "9", candidates: ["a", "b"]))),
            ([7, 8], nil, ["c"], .failure(Unmatched(subject: "single window", query: nil, candidates: ["#7", "#8"]))),
        ] as [([Int], String?, [String], Result<Int, Unmatched>)]
    )
    func singlesOutOneMatch(matches: [Int], query: String?, candidates: [String], expected: Result<Int, Unmatched>) {
        expectNoDifference(Unmatched.single(matches, subject: "window", query: query, candidates: candidates, named: { match in "#\(match)" }), expected)
    }

    @Test(
        arguments: [
            ("9", [], "No window matching 9"),
            ("9", ["a"], "No window matching 9, candidates: a"),
            (nil, [], "No window"),
            (nil, ["a"], "No window, candidates: a"),
            ("win", ["dialog", "Window 1", "window 2"], "No window matching win, nearest: Window 1 and window 2"),
            ("x", ["x1", "x2", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10"], "No window matching x, nearest: x1, x2, x3, x4, x5, x6, x7, x8, and 2 more"),
            ("9", ["a", "b", "c", "d", "e", "f", "g", "h"], "No window matching 9, candidates: a, b, c, d, e, f, g, and h"),
            ("9", ["a", "b", "c", "d", "e", "f", "g", "h", "i"], "No window matching 9, none of 9 candidates is near"),
        ] as [(String?, [String], String)]
    )
    func describesTheMissFromItsQueryAndCandidates(query: String?, candidates: [String], expected: String) {
        expectNoDifference(Unmatched(subject: "window", query: query, candidates: candidates).localizedDescription, expected)
    }
}
