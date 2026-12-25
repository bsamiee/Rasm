internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private indirect enum Failure: CustomTestStringConvertible, Sendable {
    case queue(MTL4CommandQueueError.Code, [Self] = [])
    case driver(Int)

    var error: NSError {
        switch self {
        case .queue(let code, let causes):
            NSError(domain: MTL4CommandQueueError.errorDomain, code: code.rawValue, userInfo: causes.isEmpty ? [:] : [NSMultipleUnderlyingErrorsKey: causes.map(\.error)])
        case .driver(let code): NSError(domain: "IOGPUCommandQueueErrorDomain", code: code)
        }
    }

    var testDescription: String {
        switch self {
        case .queue(let code, let causes): "\(code) \(causes.map(\.testDescription))"
        case .driver(let code): "IOGPU \(code)"
        }
    }

    static func reported(_ codes: Int...) -> Self { .queue(.timeout, codes.map { code in .queue(.internal, [.driver(code)]) }) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct SubmissionFailureTests {
    @Test(arguments: [
        (Failure.reported(2), true), (.reported(3), true), (.reported(4), true), (.reported(5), false), (.reported(8), false), (.reported(11), true), (.reported(14), true), (.reported(5, 5), false),
        (.reported(5, 3), true), (.queue(.outOfMemory), false), (.queue(.timeout), true), (.queue(.timeout, [.reported(5), .queue(.internal)]), true)
    ]) private func workIsRepeatedOnlyWhereItDidNotCauseTheFailure(_ failure: Failure, _ refuses: Bool) { #expect(RenderingError.submissionFailed(1, failure.error).refusesResubmission == refuses) }

    @Test func aFailureNestedPastReadingIsRefused() {
        let nested = (0..<8).reduce(Failure.driver(5)) { cause, _ in .queue(.timeout, [cause]) }
        #expect(RenderingError.submissionFailed(1, nested.error).refusesResubmission)
    }
}
