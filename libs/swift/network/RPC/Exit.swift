internal import Encoding
internal import Errors
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

@TaggedEncodable(cases: .capitalized) enum Reason: Sendable {
    case fail(error: EncodedError)
    case die(defect: EncodedError)
    case interrupt(fiberId: JSONValue = .null)

    var cause: any Error {
        switch self {
        case .fail(let encoded), .die(let encoded): encoded.error
        case .interrupt: CancellationError()
        }
    }
}

@TaggedEncodable(cases: .capitalized) enum Cause: Sendable {
    case cause(code: Int = 0, message: String, data: [Reason])

    init(error: any Error) {
        let reasons: [Reason] =
            switch error {
            case let aggregate as AggregateError<Reason>: aggregate.errors
            case is CancellationError: [.interrupt()]
            default: [.fail(error: EncodedError(error: error))]
            }
        self = .cause(message: (reasons.first?.cause ?? error).localizedDescription, data: reasons)
    }
}
