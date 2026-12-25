internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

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

@TaggedEncodable(cases: .capitalized) enum Cause: Error {
    case cause(code: Int = 0, message: String, data: [Reason])

    init(_ reason: Reason) { self = .cause(message: reason.cause.localizedDescription, data: [reason]) }

    init(error: any Error) {
        self =
            switch error {
            case let stated as Self: stated
            case is CancellationError: Self(.interrupt())
            default: Self(.fail(error: EncodedError(error)))
            }
    }
}
