internal import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public protocol RepresentativeError: Error, Encodable {}

public struct ErrorCause: Sendable {
    public let error: any Error
    public let parent: Int?
    public let depth: Int

    public var message: String { Encoding::message(of: error) }

    fileprivate func isSame(as other: any Error) -> Bool { type(of: error) is AnyClass && type(of: other) is AnyClass && (error as AnyObject) === (other as AnyObject) }
}

@MemberwiseInit(.public) public struct EncodedError: Encodable, Sendable {
    public enum Causes: Sendable {
        case nested
        case promoted
    }

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case name
        case reason
        case values
        case message
        case recoverySuggestion
        case cause
    }

    private struct Statement: Encodable {
        let error: any Error
        let cause: [Self]

        func encode(to encoder: any Encoder) throws(any Error) {
            switch error {
            case let representative as any RepresentativeError: try representative.encode(to: encoder)
            default: try encodeFields(to: encoder)
            }
        }

        func encodeFields(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            switch error {
            case let failure as any DomainError:
                let (reason, values) = (failure.reason, failure.reason.values)
                try fields.encode(type(of: failure).errorDomain, forKey: .tag)
                try fields.encode(reason.name, forKey: .reason)
                try fields.encode(values, forKey: .values)
                try fields.encode(reason.sentence(stating: values), forKey: .message)
                try fields.encodeIfPresent(failure.recoverySuggestion, forKey: .recoverySuggestion)
            default:
                let isBridged = type(of: error) is NSError.Type || error is any CustomNSError
                try fields.encode(isBridged ? (error as NSError).domain : String(describing: type(of: error)), forKey: .name)
                try fields.encode(message(of: error), forKey: .message)
                try fields.encodeIfPresent((error as NSError).localizedRecoverySuggestion, forKey: .recoverySuggestion)
            }
            try fields.encodeIfPresent(cause.first, forKey: .cause)
        }
    }

    @Init(label: "_") public let error: any Error
    @Init(default: Causes.promoted) public let causes: Causes
    @Init(default: 2) public let maximumDepth: Int

    public func encode(to encoder: any Encoder) throws(any Error) {
        let found = error.causes(maximumDepth: maximumDepth)
        let representative = causes == .promoted ? found.lazy.compactMap { $0.error as? any RepresentativeError }.first : nil
        try (representative ?? statement(over: found) as any Encodable).encode(to: encoder)
    }

    func encodeFields(to encoder: any Encoder) throws(any Error) { try statement(over: error.causes(maximumDepth: maximumDepth)).encodeFields(to: encoder) }

    private func statement(over found: [ErrorCause]) -> Statement {
        let chain = sequence(first: found.startIndex) { index in found.firstIndex { $0.parent == index } }.map { found[$0].error }
        return chain.dropLast().reversed().reduce(Statement(error: chain.last ?? error, cause: [])) { cause, error in Statement(error: error, cause: [cause]) }
    }
}

public struct EncodedResult<Success: Encodable & Sendable>: Encodable, Sendable {
    private enum CodingKeys: String, CodingKey { case error = "$error" }

    public let result: Result<Success, any Error>

    public init(_ result: Result<Success, some Error>) { self.result = result.mapError { error -> any Error in error } }

    public func encode(to encoder: any Encoder) throws(any Error) {
        switch result {
        case .success(let value):
            var container = encoder.singleValueContainer()
            try container.encode(value)
        case .failure(let error):
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(EncodedError(error), forKey: .error)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension KeyedEncodingContainer {
    public mutating func encodeIfPresent(_ result: Result<some Encodable & Sendable, some Error>?, forKey key: Key) throws(any Error) {
        try encodeIfPresent(result.map { result in EncodedResult(result) }, forKey: key)
    }
}

extension Error {
    public var underlyingErrors: [any Error] {
        switch self {
        case let failure as any DomainError: return failure.underlyingErrors
        default:
            let info = (self as? any CustomNSError)?.errorUserInfo ?? (self as NSError).userInfo
            return [info[NSUnderlyingErrorKey] as? any Error].compactMap(\.self) + (info[NSMultipleUnderlyingErrorsKey] as? [Any] ?? []).compactMap { $0 as? any Error }
        }
    }

    public func causes(maximumDepth: Int = 2, underlying: @escaping (any Error) -> [any Error] = { $0.underlyingErrors }) -> [ErrorCause] {
        let root = ErrorCause(error: self, parent: nil, depth: 0)
        let levels = sequence(state: (found: [root], frontier: 0..<1, depth: 0)) { walk -> [ErrorCause]? in
            let (found, frontier, depth) = walk
            let next = (depth < maximumDepth ? frontier : 0..<0).flatMap { parent in
                underlying(found[parent].error).filter { error in !sequence(first: parent, next: { found[$0].parent }).contains { found[$0].isSame(as: error) } }.map { error in
                    ErrorCause(error: error, parent: parent, depth: depth + 1)
                }
            }
            walk = (found + next, found.endIndex..<(found.endIndex + next.count), depth + 1)
            return next.isEmpty ? nil : next
        }
        return [root] + levels.joined()
    }
}
