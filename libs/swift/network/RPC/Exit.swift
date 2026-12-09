import Encoding
import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case tag = "_tag"
    case error, defect, fiberId, code, message, data, causesTruncated
}

// --- [MODELS] --------------------------------------------------------------------------

enum Reason: Encodable, Sendable {
    case fail(any Error)
    case die(any Error)
    case interrupt

    init(failing error: any Error) { self = error is CancellationError ? .interrupt : .fail(error) }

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
        try fields.encode(error.map(EncodedError.init(error:)), forKey: key)
    }
}

struct Cause: Encodable, Sendable {
    private static let maxReasons = 64
    let error: any Error

    func encode(to encoder: any Encoder) throws {
        let reasons: [Reason]
        let truncated: Bool
        if let aggregate = error as? AggregateError<Reason> {
            let all = aggregate.errors
            reasons = Array(all.prefix(Self.maxReasons))
            truncated = all.count > Self.maxReasons
        } else if error is CancellationError {
            (reasons, truncated) = ([.interrupt], false)
        } else {
            let info = (error as NSError).userInfo
            let grouped = info[NSMultipleUnderlyingErrorsKey] as? [any Error] ?? []
            let primary = (info[NSUnderlyingErrorKey] as? any Error).map(Reason.init(failing:))
            if grouped.isEmpty {
                (reasons, truncated) = ([.fail(error)], false)
            } else {
                let available = Self.maxReasons - 1 - (primary == nil ? 0 : 1)
                let members = grouped.prefix(available).map(Reason.init(failing:))
                reasons = [.fail(error)] + (primary.map { [$0] } ?? []) + members
                truncated = (1 + (primary == nil ? 0 : 1) + grouped.count) > Self.maxReasons
            }
        }
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode("Cause", forKey: .tag)
        try fields.encode(0, forKey: .code)
        try fields.encode((reasons.first?.cause ?? error).localizedDescription, forKey: .message)
        try fields.encode(reasons, forKey: .data)
        if truncated { try fields.encode(truncated, forKey: .causesTruncated) }
    }
}
