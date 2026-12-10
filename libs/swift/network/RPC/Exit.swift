internal import Encoding
internal import Errors
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case tag = "_tag"
    case error, defect, fiberId, code, message, data
}

// --- [MODELS] --------------------------------------------------------------------------

enum Reason: Encodable, Sendable {
    case fail(any Error)
    case die(any Error)
    case interrupt

    var cause: any Error {
        switch self {
            case .fail(let error), .die(let error): error
            case .interrupt: CancellationError()
        }
    }

    func encode(to encoder: any Encoder) throws {
        let (tag, key, error): (String, CodingKeys, (any Error)?) =
            switch self {
                case .fail(let error): ("Fail", .error, error)
                case .die(let error): ("Die", .defect, error)
                case .interrupt: ("Interrupt", .fiberId, nil)
            }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(tag, forKey: .tag)
        try fields.encode(error.map { cause in EncodedError(error: cause) }, forKey: key)
    }
}

struct Cause: Encodable, Sendable {
    let error: any Error

    func encode(to encoder: any Encoder) throws {
        let reasons: [Reason] =
            switch error {
                case let aggregate as AggregateError<Reason>: aggregate.errors
                case is CancellationError: [.interrupt]
                default: [.fail(error)]
            }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode("Cause", forKey: .tag)
        try fields.encode(0, forKey: .code)
        try fields.encode((reasons.first?.cause ?? error).localizedDescription, forKey: .message)
        try fields.encode(reasons, forKey: .data)
    }
}
