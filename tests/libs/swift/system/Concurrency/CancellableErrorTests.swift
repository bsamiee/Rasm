internal import Foundation
internal import Testing

@testable internal import Concurrency

// --- [FIXTURES] ------------------------------------------------------------------------

private struct Status: CancellableError, Equatable {
    static let cancelled = Self(code: 89)
    let code: Int
}

private enum Failure: CancellableError {
    case refused(reason: String)
    case underlying(any Error)
    case cancelled
    case timedOut
}

private enum Batch: CancellableError {
    case cancelled
    case aggregate([Self])

    var isCancellation: Bool {
        switch self {
        case .cancelled: true
        case .aggregate(let failures): failures.first?.isCancellation == true
        }
    }
}

private let errors: [(error: any Error, isCancellation: Bool)] = [
    (CancellationError(), true), (CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: "Closed"]), true), (CocoaError(.fileNoSuchFile), false), (POSIXError(.EIO), false),
    (Status.cancelled, true), (Status(code: 5), false), (Failure.cancelled, true), (Failure.refused(reason: "cancelled"), false), (Failure.underlying(Failure.cancelled), false),
    (Failure.timedOut, false), (Batch.aggregate([.cancelled, .aggregate([])]), true), (Batch.aggregate([.aggregate([]), .cancelled]), false)
]

// --- [TESTS] ---------------------------------------------------------------------------

struct CancellableErrorTests { @Test(arguments: errors) func aCancellationIsReadFromAnyError(error: any Error, isCancellation: Bool) { #expect(error.isCancellation == isCancellation) } }
