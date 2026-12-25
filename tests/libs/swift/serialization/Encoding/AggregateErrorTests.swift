internal import CasePaths
internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

@CasePathable @DomainError private enum FormError: AggregateError, Equatable {
    case refused(field: Int)
    case unreleased
    case aggregate([Self])
}

private let rows = zip(Gen.frequency((2, Gen.always([Int]())), (1, Gen.int(in: 0...9).array(of: 1...3))), Gen.int(in: -99...99))

private func outcome(_ row: (refused: [Int], value: Int)) -> Result<Int, FormError> { FormError(row.refused.map(FormError.refused)).map(Result.failure) ?? .success(row.value) }

private let cleanupCases: [(Result<Int, FormError>, Result<Void, FormError>, Result<Int, FormError>)] = [
    (.success(7), .success(()), .success(7)), (.failure(.refused(field: 1)), .success(()), .failure(.refused(field: 1))), (.success(7), .failure(.unreleased), .failure(.unreleased)),
    (.failure(.refused(field: 1)), .failure(.unreleased), .failure(.aggregate([.refused(field: 1), .unreleased])))
]

// --- [TESTS] ---------------------------------------------------------------------------

struct AggregateErrorTests {
    @Test func combinesEveryFailureInArgumentOrderElseEverySuccess() async {
        await propertyCheck(
            input: zip(rows, rows, rows),
            perform: { first, second, third in
                let combined = Result { () throws(FormError) in try FormError.combine(outcome(first), outcome(second), outcome(third)) }.map { first, second, third in [first, second, third] }
                let refused = (first.0 + second.0 + third.0).map(FormError.refused)
                expectNoDifference(combined, FormError(refused).map(Result.failure) ?? .success([first.1, second.1, third.1]))
                expectNoDifference(FormError(refused)?.errors ?? [], refused)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func mapsEveryElementKeepingEveryFailureInOrder() async {
        await propertyCheck(
            input: Gen.int(in: -50...50).array(of: 0...20),
            perform: { numbers in
                let mapped = Result { () throws(FormError) in
                    try numbers.mapCollectingErrors { number throws(FormError) in
                        switch number {
                        case ..<0: throw .refused(field: number)
                        default: -number
                        }
                    }
                }
                let refused = numbers.filter { number in number < 0 }.map(FormError.refused)
                expectNoDifference(mapped, FormError(refused).map(Result.failure) ?? .success(numbers.map { number in -number }))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func holdsNoAggregateOfFewerThanTwoErrors() {
        expectNoDifference(FormError([]), nil)
        expectNoDifference(FormError([nil, .unreleased]), .unreleased)
        expectNoDifference(FormError.unreleased.adding([nil]), .unreleased)
        let both = FormError.unreleased.adding([.aggregate([.refused(field: 1), .refused(field: 2)])])
        expectNoDifference(both, .aggregate([.unreleased, .refused(field: 1), .refused(field: 2)]))
        expectNoDifference((both as NSError).underlyingErrors.count, 3)
    }

    @Test func statesEachErrorOfAnAggregateOnItsOwnLine() throws {
        let both = FormError.refused(field: 1).adding([.unreleased])
        expectNoDifference(both.errorDescription, "refused 1\nunreleased")
        expectNoDifference(
            String(decoding: try JSONEncoder(outputFormatting: .sortedKeys).encode(EncodedError(both)), as: UTF8.self),
            #"{"_tag":"FormError","cause":{"_tag":"FormError","message":"refused 1","reason":"refused","values":["1"]},"message":"refused 1\nunreleased","reason":"aggregate","values":["refused 1","unreleased"]}"#
        )
    }

    @Test(arguments: cleanupCases) private func runsCleanupAfterEveryOutcome(body: Result<Int, FormError>, closing: Result<Void, FormError>, expected: Result<Int, FormError>) {
        var calls: [String] = []
        let outcome = Result { () throws(FormError) in
            try FormError.withCleanup(
                { () throws(FormError) in
                    calls.append("body")
                    return try body.get()
                },
                cleanup: { () throws(FormError) in
                    calls.append("cleanup")
                    try closing.get()
                })
        }
        expectNoDifference(outcome, expected)
        expectNoDifference(calls, ["body", "cleanup"])
    }

    @Test func runsTheCleanupOfACancelledBodyUncancelled() async {
        let task = Task { () async -> [Bool] in
            var states: [Bool] = []
            _ = await Result { () async throws(FormError) in
                try await FormError.withCleanup(
                    { () async throws(FormError) in
                        _ = await AsyncStream<Int> { _ in }.first { _ in true }
                        states.append(Task.isCancelled)
                    }, cleanup: { () async throws(FormError) in states.append(Task.isCancelled) })
            }
            return states
        }
        task.cancel()
        let cancelled = await task.value
        expectNoDifference(cancelled, [true, false])
    }
}
