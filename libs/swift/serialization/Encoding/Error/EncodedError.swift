internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol RepresentativeError: Error, Encodable {}

public struct ErrorCause: Sendable {
    public let error: any Error
    public let parent: Int?
    public let depth: Int

    public var message: String { Encoding::message(of: error) }

    fileprivate func isSame(as other: any Error) -> Bool { type(of: error) is AnyClass && type(of: other) is AnyClass && (error as AnyObject) === (other as AnyObject) }
}

public struct EncodedError: Encodable, Sendable {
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

        private func encodeFields(to encoder: any Encoder) throws(any Error) {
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
                try fields.encode((error as NSError).domain, forKey: .name)
                try fields.encode(message(of: error), forKey: .message)
                try fields.encodeIfPresent((error as NSError).localizedRecoverySuggestion, forKey: .recoverySuggestion)
            }
            try fields.encodeIfPresent(cause.first, forKey: .cause)
        }
    }

    public let error: any Error
    public let causes: Causes
    public let maximumDepth: Int

    public init(_ error: any Error, causes: Causes = .promoted, maximumDepth: Int = 2) { (self.error, self.causes, self.maximumDepth) = (error, causes, maximumDepth) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let found = error.causes(maximumDepth: maximumDepth) { ($0 as? any DomainError)?.reason.underlyingErrors ?? $0.underlyingErrors }
        let representative = causes == .promoted ? found.lazy.compactMap { $0.error as? any RepresentativeError }.first : nil
        let chain = sequence(first: found.startIndex) { index in found.firstIndex { $0.parent == index } }.map { found[$0].error }
        let nested = chain.dropLast().reversed().reduce(Statement(error: chain.last ?? error, cause: [])) { cause, error in Statement(error: error, cause: [cause]) }
        try (representative ?? nested as any Encodable).encode(to: encoder)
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

extension Error {
    public var underlyingErrors: [any Error] {
        switch self {
        case let failure as any DomainError: return failure.underlyingErrors
        default:
            let info = (self as? any CustomNSError)?.errorUserInfo ?? (self as NSError).userInfo
            return [info[NSUnderlyingErrorKey] as? any Error].compactMap(\.self) + (info[NSMultipleUnderlyingErrorsKey] as? [Any] ?? []).compactMap { $0 as? any Error }
        }
    }

    public func causes(maximumDepth: Int = 2, underlying: (any Error) -> [any Error] = \.underlyingErrors) -> [ErrorCause] {
        let root = ErrorCause(error: self, parent: nil, depth: 0)
        return (0..<max(0, maximumDepth)).reduce(into: (found: [root], frontier: 0..<1)) { walk, depth in
            let (found, frontier) = walk
            let next = frontier.flatMap { parent in
                underlying(found[parent].error).filter { error in !sequence(first: parent, next: { found[$0].parent }).contains { found[$0].isSame(as: error) } }.map { error in
                    ErrorCause(error: error, parent: parent, depth: depth + 1)
                }
            }
            walk = (found + next, found.endIndex..<(found.endIndex + next.count))
        }.found
    }
}
