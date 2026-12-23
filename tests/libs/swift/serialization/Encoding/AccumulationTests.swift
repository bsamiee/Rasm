internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

private func refusals<Value>(_ result: Result<Value, AggregateError<SampleError>>) -> [String] {
    switch result {
    case .success: []
    case .failure(let error): error.errors.map(\.field)
    }
}

// --- [FIXTURES] ------------------------------------------------------------------------

private struct SampleError: Error, Equatable, LocalizedError {
    let field: String

    var errorDescription: String? { "Refused \(field)" }
}

private let rows = zip(Gen.frequency((2, Gen.always([Int]())), (1, Gen.int(in: 0...9).array(of: 1...3))), Gen.int(in: -99...99))

private let cleanupCases: [(Result<Int, SampleError>, Result<Void, SampleError>, Result<Int, SampleError>, [String])] = [
    (.success(7), .success(()), .success(7), ["body", "cleanup"]), (.failure(SampleError(field: "body")), .success(()), .failure(SampleError(field: "body")), ["body", "cleanup"]),
    (.success(7), .failure(SampleError(field: "cleanup")), .failure(SampleError(field: "cleanup")), ["body", "cleanup"]),
    (.failure(SampleError(field: "body")), .failure(SampleError(field: "cleanup")), .failure(SampleError(field: "body+cleanup")), ["body", "cleanup", "combine"])
]

private func outcome(_ row: (refused: [Int], value: Int)) -> Result<Int, AggregateError<SampleError>> {
    row.refused.first.map { first in .failure(AggregateError(first: SampleError(field: String(first)), remaining: row.refused.dropFirst().map { field in SampleError(field: String(field)) })) }
        ?? .success(row.value)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct AccumulationTests {
    @Test func combinesEveryFailureInArgumentOrderElseEverySuccess() async {
        await propertyCheck(
            input: zip(rows, rows, rows),
            perform: { first, second, third in
                let combined = AggregateError.combine(outcome(first), outcome(second), outcome(third)).map { first, second, third in [first, second, third] }
                let refused = (first.0 + second.0 + third.0).map(String.init)
                expectNoDifference(refusals(combined), refused)
                expectNoDifference(try? combined.get(), refused.isEmpty ? [first.1, second.1, third.1] : nil)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func traversesEveryElementKeepingEveryFailureInOrder() async {
        await propertyCheck(
            input: Gen.int(in: -50...50).array(of: 0...20),
            perform: { numbers in
                let traversed = AggregateError.traverse(numbers) { number in
                    number < 0 ? .failure(AggregateError(first: SampleError(field: String(number)), remaining: [SampleError(field: "again \(number)")])) : .success(-number)
                }
                let refused = numbers.filter { number in number < 0 }.flatMap { number in [String(number), "again \(number)"] }
                expectNoDifference(refusals(traversed), refused)
                expectNoDifference(try? traversed.get(), refused.isEmpty ? numbers.map { number in -number } : nil)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func holdsAtLeastOneErrorAndBridgesEachAsUnderlying() throws {
        let errors = try #require(AggregateError([SampleError(field: "a"), SampleError(field: "b")]))
        expectNoDifference(errors.first, SampleError(field: "a"))
        expectNoDifference(errors.remaining, [SampleError(field: "b")])
        expectNoDifference(errors, AggregateError(first: SampleError(field: "a"), remaining: [SampleError(field: "b")]))
        expectNoDifference(AggregateError([SampleError]())?.errors, nil)
        expectNoDifference((errors as NSError).userInfo[NSMultipleUnderlyingErrorsKey] as? [SampleError], [SampleError(field: "a"), SampleError(field: "b")])
    }

    @Test(arguments: cleanupCases) private func cleanupReconcilesTypedOutcomesInExecutionOrder(
        body: Result<Int, SampleError>, closing: Result<Void, SampleError>, expected: Result<Int, SampleError>, order: [String]
    ) {
        var calls: [String] = []
        let outcome = Result { () throws(SampleError) in
            try AggregateError.withCleanup(
                { () throws(SampleError) in
                    calls.append("body")
                    return try body.get()
                },
                cleanup: { () throws(SampleError) in
                    calls.append("cleanup")
                    try closing.get()
                },
                combine: { primary, cleanup in
                    calls.append("combine")
                    return SampleError(field: "\(primary.field)+\(cleanup.field)")
                })
        }
        expectNoDifference(outcome, expected)
        expectNoDifference(calls, order)
    }

    @Test(arguments: cleanupCases) private func asyncCleanupReconcilesTypedOutcomesInExecutionOrder(
        body: Result<Int, SampleError>, closing: Result<Void, SampleError>, expected: Result<Int, SampleError>, order: [String]
    ) async {
        var calls: [String] = []
        let outcome = await Result { () async throws(SampleError) in
            try await AggregateError.withCleanup(
                { () async throws(SampleError) in
                    await Task.yield()
                    calls.append("body")
                    return try body.get()
                },
                cleanup: { () async throws(SampleError) in
                    await Task.yield()
                    calls.append("cleanup")
                    try closing.get()
                },
                combine: { primary, cleanup in
                    calls.append("combine")
                    return SampleError(field: "\(primary.field)+\(cleanup.field)")
                })
        }
        expectNoDifference(outcome, expected)
        expectNoDifference(calls, order)
    }

    @Test func untypedCleanupAggregatesBothFailuresInOrder() {
        let primary = SampleError(field: "body")
        let closing = SampleError(field: "cleanup")
        let failure = #expect(throws: AggregateError<any Error>.self) { try AggregateError.withCleanup({ () throws -> Int in throw primary }, cleanup: { throw closing }) }
        expectNoDifference(failure?.errors.compactMap { error in error as? SampleError }, [primary, closing])
    }

    @Test func asyncUntypedCleanupAggregatesBothFailuresInOrder() async {
        let primary = SampleError(field: "body")
        let closing = SampleError(field: "cleanup")
        let failure = await #expect(throws: AggregateError<any Error>.self) {
            try await AggregateError.withCleanup(
                { () async throws -> Int in
                    await Task.yield()
                    throw primary
                },
                cleanup: { () async throws in
                    await Task.yield()
                    throw closing
                })
        }
        expectNoDifference(failure?.errors.compactMap { error in error as? SampleError }, [primary, closing])
    }
}
