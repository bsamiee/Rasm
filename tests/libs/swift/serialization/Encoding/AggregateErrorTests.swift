internal import CasePaths
internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private let rows = zip(Gen.frequency((2, Gen.always([Int]())), (1, Gen.int(in: 0...9).array(of: 1...3))), Gen.int(in: -99...99))

private let cleanupCases: [(Result<Int, FormError>, Result<Void, FormError>, Result<Int, FormError>)] = [
    (.success(7), .success(()), .success(7)), (.failure(.refused(field: 1)), .success(()), .failure(.refused(field: 1))), (.success(7), .failure(.unreleased), .failure(.unreleased)),
    (.failure(.refused(field: 1)), .failure(.unreleased), .failure(.aggregate([.refused(field: 1), .unreleased]))),
    (.failure(.aggregate([])), .failure(.unreleased), .failure(.aggregate([.aggregate([]), .unreleased])))
]

private struct OwnedValue: ~Copyable {
    let value: Int
    let releases: Recorded<Int>

    deinit { releases.append(value) }
}

@CasePathable @DomainError private enum FormError: AggregateError, Equatable {
    case refused(field: Int)
    case unreleased
    case aggregate([Self])
}

private func outcome(_ row: (refused: [Int], value: Int)) -> Result<Int, FormError> { FormError(row.refused.map(FormError.refused)).map(Result.failure) ?? .success(row.value) }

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

    @Test func mapsEveryElementKeepingEveryFailureAndOptionalNilsInOrder() async throws {
        await propertyCheck(
            input: Gen.int(in: -50...50).array(of: 0...20),
            perform: { numbers in
                var visited: [Int] = []
                let mapped = Result { () throws(FormError) in
                    try numbers.mapCollectingErrors { number throws(FormError) in
                        visited.append(number)
                        return switch number {
                        case ..<0: throw .refused(field: number)
                        default: -number
                        }
                    }
                }
                expectNoDifference(visited, numbers)
                let refused = numbers.filter { number in number < 0 }.map(FormError.refused)
                expectNoDifference(mapped, FormError(refused).map(Result.failure) ?? .success(numbers.map { number in -number }))
            }, sourceLocation: #Testing::sourceLocation)
        expectNoDifference(try [1, 0, 2].mapCollectingErrors { number throws(FormError) -> Int? in number == 0 ? nil : number }, [1, nil, 2])
    }

    @Test func holdsNoAggregateOfFewerThanTwoErrorsAndFormatsEachOnItsOwnLine() throws {
        expectNoDifference(FormError([]), nil)
        expectNoDifference(FormError([nil]), nil)
        expectNoDifference(FormError([.aggregate([])]), .aggregate([]))
        expectNoDifference(FormError([.aggregate([]), .unreleased]), .aggregate([.aggregate([]), .unreleased]))
        expectNoDifference(FormError([nil, .unreleased]), .unreleased)
        expectNoDifference(FormError.unreleased.adding([nil]), .unreleased)
        let both = FormError.unreleased.adding([.aggregate([.refused(field: 1), .refused(field: 2)])])
        expectNoDifference(both, .aggregate([.unreleased, .refused(field: 1), .refused(field: 2)]))
        expectNoDifference((both as NSError).underlyingErrors.count, 3)

        let pair = FormError.refused(field: 1).adding([.unreleased])
        expectNoDifference(pair.errorDescription, "refused 1\nunreleased")
        expectNoDifference(
            try json(EncodedError(pair), using: JSONEncoder(outputFormatting: .sortedKeys)),
            #"{"_tag":"FormError","cause":{"_tag":"FormError","message":"refused 1","reason":"refused","values":["1"]},"message":"refused 1\nunreleased","reason":"aggregate","values":["refused 1","unreleased"]}"#
        )
    }

    @Test(arguments: cleanupCases) private func runsCleanupAndConsumesNoncopyableSuccessOnce(body: Result<Int, FormError>, closing: Result<Void, FormError>, expected: Result<Int, FormError>) async {
        let expectedReleases = body.success.map { [$0] } ?? []
        func produce(_ releases: Recorded<Int>) throws(FormError) -> OwnedValue { OwnedValue(value: try body.get(), releases: releases) }

        let combined = Result { () throws(FormError) in try FormError.combine(body, closing).0 }
        expectNoDifference(combined, expected)
        let directReleases = Recorded<Int>()
        let direct = Result { () throws(FormError) in try Result { () throws(FormError) in try produce(directReleases) }.joined(with: closing.failure).value }
        expectNoDifference(direct, expected)
        expectNoDifference(directReleases.elements, expectedReleases)

        let calls = Recorded<String>()
        let releases = Recorded<Int>()
        func acquire() throws(FormError) -> OwnedValue {
            calls.append("body")
            return try produce(releases)
        }
        func cleanup() throws(FormError) {
            calls.append("cleanup")
            try closing.get()
        }

        let synchronous = Result { () throws(FormError) in try FormError.withCleanup(acquire, cleanup: cleanup).value }
        expectNoDifference(synchronous, expected)
        expectNoDifference(calls.elements, ["body", "cleanup"])
        expectNoDifference(releases.elements, expectedReleases)

        let asynchronous = await Result { () async throws(FormError) in
            try await FormError.withCleanup(
                { () async throws(FormError) -> OwnedValue in
                    await Task.yield()
                    return try acquire()
                },
                cleanup: { () async throws(FormError) in
                    await Task.yield()
                    try cleanup()
                }
            ).value
        }
        expectNoDifference(asynchronous, expected)
        expectNoDifference(calls.elements, ["body", "cleanup", "body", "cleanup"])
        expectNoDifference(releases.elements, expectedReleases + expectedReleases)
    }

    @Test func runsTheCleanupOfACancelledBodyUncancelled() async {
        let task = Task { () async -> [Bool] in
            var states: [Bool] = []
            _ = await Result { () async throws(FormError) in
                try await FormError.withCleanup(
                    { () async throws(FormError) in
                        Task.cancelCurrent()
                        states.append(Task.isCancelled)
                    }, cleanup: { () async throws(FormError) in states.append(Task.isCancelled) })
            }
            states.append(Task.isCancelled)
            return states
        }
        let states = await task.value
        expectNoDifference(states, [true, false, true])
    }
}
