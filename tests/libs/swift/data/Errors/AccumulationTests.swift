import CustomDump
import Errors
import Foundation
import PropertyBased
import Testing

// --- [ERRORS] --------------------------------------------------------------------------

private struct SampleError: Error, Equatable, LocalizedError {
    let field: String

    var errorDescription: String? { "Refused \(field)" }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private let rows = zip(Gen.frequency((2, Gen.always([Int]())), (1, Gen.int(in: 0...9).array(of: 1...3))), Gen.int(in: -99...99))

private func outcome(_ row: (refused: [Int], value: Int)) -> Result<Int, AggregateError<SampleError>> {
    row.refused.first.map { first in
        .failure(AggregateError(first: SampleError(field: String(first)), remaining: row.refused.dropFirst().map { field in SampleError(field: String(field)) }))
    } ?? .success(row.value)
}

private func refusals<Value>(_ result: Result<Value, AggregateError<SampleError>>) -> [String] {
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
                number < 0 ? .failure(AggregateError(first: SampleError(field: String(number)), remaining: [SampleError(field: "again \(number)")])) : .success(-number)
            }
            let refused = numbers.filter { number in number < 0 }.flatMap { number in [String(number), "again \(number)"] }
            expectNoDifference(refusals(traversed), refused)
            expectNoDifference(try? traversed.get(), refused.isEmpty ? numbers.map { number in -number } : nil)
        }
    }

    @Test
    func holdsAtLeastOneErrorAndBridgesEachAsUnderlying() throws {
        let errors = try #require(AggregateError([SampleError(field: "a"), SampleError(field: "b")]))
        expectNoDifference(errors.first, SampleError(field: "a"))
        expectNoDifference(errors.remaining, [SampleError(field: "b")])
        expectNoDifference(errors, AggregateError(first: SampleError(field: "a"), remaining: [SampleError(field: "b")]))
        expectNoDifference(AggregateError([SampleError]())?.errors, nil)
        expectNoDifference((errors as NSError).userInfo[NSMultipleUnderlyingErrorsKey] as? [SampleError], [SampleError(field: "a"), SampleError(field: "b")])
    }
}
