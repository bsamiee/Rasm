internal import CasePaths
internal import CustomDump
internal import Encoding
internal import Foundation
internal import PropertyBased
internal import Synchronization
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private final class ReleaseCounter: Sendable { let count = Atomic(0) }

private struct OwnedValue: ~Copyable {
    let value: Int
    let releases: ReleaseCounter

    deinit { releases.count.add(1, ordering: .relaxed) }
}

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

    @Test(arguments: cleanupCases) private func runsCleanupAndConsumesNoncopyableSuccessOnce(
        body: Result<Int, FormError>, closing: Result<Void, FormError>, expected: Result<Int, FormError>
    ) async {
        let expectedReleases =
            switch body {
            case .success: 1
            case .failure: 0
            }
        let cleanupFailure: FormError? =
            switch closing {
            case .success: nil
            case .failure(let error): error
            }
        func produce(_ releases: ReleaseCounter) throws(FormError) -> OwnedValue { OwnedValue(value: try body.get(), releases: releases) }

        let directReleases = ReleaseCounter()
        let direct = Result { () throws(FormError) in try Result { () throws(FormError) in try produce(directReleases) }.joined(with: cleanupFailure).value }
        expectNoDifference(direct, expected)
        expectNoDifference(directReleases.count.load(ordering: .relaxed), expectedReleases)

        var syncCalls: [String] = []
        let syncReleases = ReleaseCounter()
        let syncOutcome = Result { () throws(FormError) in
            try FormError.withCleanup(
                { () throws(FormError) -> OwnedValue in
                    syncCalls.append("body")
                    return try produce(syncReleases)
                },
                cleanup: { () throws(FormError) in
                    syncCalls.append("cleanup")
                    try closing.get()
                }
            ).value
        }
        expectNoDifference(syncOutcome, expected)
        expectNoDifference(syncCalls, ["body", "cleanup"])
        expectNoDifference(syncReleases.count.load(ordering: .relaxed), expectedReleases)

        let asyncReleases = ReleaseCounter()
        let asyncCleanups = Atomic(0)
        let asyncOutcome = await Result { () async throws(FormError) in
            try await FormError.withCleanup(
                { () async throws(FormError) -> OwnedValue in
                    await Task.yield()
                    return try produce(asyncReleases)
                },
                cleanup: { () async throws(FormError) in
                    await Task.yield()
                    asyncCleanups.add(1, ordering: .relaxed)
                    try closing.get()
                }
            ).value
        }
        expectNoDifference(asyncOutcome, expected)
        expectNoDifference(asyncCleanups.load(ordering: .relaxed), 1)
        expectNoDifference(asyncReleases.count.load(ordering: .relaxed), expectedReleases)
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
            states.append(Task.isCancelled)
            return states
        }
        task.cancel()
        let states = await task.value
        expectNoDifference(states, [true, false, true])
    }
}
