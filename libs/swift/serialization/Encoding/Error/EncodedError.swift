internal import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public protocol RepresentativeError: Error, Encodable {}

public struct ErrorCause: Sendable {
    public let error: any Error
    public let parent: Int?
    public let depth: Int

    public var message: String { error.encodedMessage }

    fileprivate var identity: ObjectIdentifier? { type(of: error) is AnyClass ? ObjectIdentifier(error as AnyObject) : nil }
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
        let causes: ArraySlice<ErrorCause>

        func encode(to encoder: any Encoder) throws(any Error) {
            let index = causes.startIndex
            var fields: KeyedEncodingContainer<CodingKeys>
            switch causes[index].error {
            case let failure as any DomainError:
                fields = encoder.container(keyedBy: CodingKeys.self)
                let reason = failure.reason
                let values = reason.values
                try fields.encode(type(of: failure).errorDomain, forKey: .tag)
                try fields.encode(reason.name, forKey: .reason)
                try fields.encode(values, forKey: .values)
                try fields.encode(reason.sentence(stating: values), forKey: .message)
                try fields.encodeIfPresent(failure.recoverySuggestion, forKey: .recoverySuggestion)
            case let representative as any RepresentativeError:
                try representative.encode(to: encoder)
                return
            case let error:
                fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(error.hasFoundationDomain ? (error as NSError).domain : String(describing: type(of: error)), forKey: .name)
                try fields.encode(error.encodedMessage, forKey: .message)
                try fields.encodeIfPresent((error as NSError).localizedRecoverySuggestion, forKey: .recoverySuggestion)
            }
            let child = causes.dropFirst().firstIndex { $0.parent == index }
            try fields.encodeIfPresent(child.map { Self(causes: causes[$0...]) }, forKey: .cause)
        }
    }

    @Init(label: "_") public let error: any Error
    @Init(default: Causes.promoted) public let causes: Causes
    @Init(default: 2) public let maximumDepth: Int

    public func encode(to encoder: any Encoder) throws(any Error) {
        let found = error.causes(maximumDepth: maximumDepth)
        let representative = causes == .promoted ? found.firstIndex { $0.error is any RepresentativeError } : nil
        try Statement(causes: found[(representative ?? found.startIndex)...]).encode(to: encoder)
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
        try encodeIfPresent(result.map(EncodedResult.init), forKey: key)
    }
}

extension Error {
    public var underlyingErrors: [any Error] {
        switch self {
        case let failure as any DomainError: return failure.underlyingErrors
        case let failure as DecodingError: return failure.context?.underlyingError.map { [$0] } ?? []
        case let failure as EncodingError: return failure.context?.underlyingError.map { [$0] } ?? []
        case let failure as any CustomNSError:
            let info = failure.errorUserInfo
            let first = info[NSUnderlyingErrorKey] as? any Error
            let rest = info[NSMultipleUnderlyingErrorsKey] as? [any Error] ?? []
            return first.map { [$0] + rest } ?? rest
        default: return (self as NSError).underlyingErrors
        }
    }

    public func causes(maximumDepth: Int = 2, underlying: (any Error) -> [any Error] = { $0.underlyingErrors }) -> [ErrorCause] {
        var found = [ErrorCause(error: self, parent: nil, depth: 0)]
        let parents = (found.startIndex...).lazy.prefix { $0 < found.endIndex && found[$0].depth < maximumDepth }
        parents.forEach { parent in
            let cause = found[parent]
            let ancestors = sequence(first: parent, next: { found[$0].parent }).lazy.compactMap { found[$0].identity }
            let children = underlying(cause.error).lazy.map { ErrorCause(error: $0, parent: parent, depth: cause.depth + 1) }
            children.filter { $0.identity.map(ancestors.contains) != true }.forEach { found.append($0) }
        }
        return found
    }
}
