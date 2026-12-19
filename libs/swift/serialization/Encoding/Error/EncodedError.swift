public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol EncodableCause: Error, Encodable { func encode(to encoder: any Encoder, message: String) throws(EncodingError) }

// --- [MODELS] --------------------------------------------------------------------------

public struct EncodedError: Encodable, Sendable {
    public enum CausePolicy: Equatable, Sendable {
        case hoist
        case nest
    }

    public static func userInfo(underlying errors: [any Error]) -> [String: Any] {
        switch errors.first {
        case nil: [:]
        case let error? where errors.count == 1: [NSUnderlyingErrorKey: error]
        default: [NSMultipleUnderlyingErrorsKey: errors]
        }
    }

    public static func userInfo(description: String) -> [String: Any] { [NSLocalizedDescriptionKey: description] }

    public struct Configuration: Equatable, Sendable {
        public var causes: CausePolicy
        public var maximumDepth: Int

        public init(causes: CausePolicy = .hoist, maximumDepth: Int = 2) {
            self.causes = causes
            self.maximumDepth = maximumDepth
        }
    }

    private enum CodingKeys: CodingKey {
        case name
        case message
        case recoverySuggestion
        case cause
    }

    public struct Cause: Sendable {
        public let original: any Error
        public let bridged: NSError
        public let parent: Int?
        public let depth: Int

        public var underlyingErrors: [any Error] {
            switch original {
            case let failure as any ModuleError: return failure.underlyingErrors
            default:
                let info = (original as? any CustomNSError)?.errorUserInfo ?? bridged.userInfo
                let single = info[NSUnderlyingErrorKey] as? any Error
                let multiple = (info[NSMultipleUnderlyingErrorsKey] as? [Any] ?? []).compactMap { $0 as? any Error }
                return [single].compactMap(\.self) + multiple
            }
        }

        fileprivate init(_ error: any Error, parent: Int?, depth: Int) {
            original = error
            bridged = .preservingCodingContext(error)
            self.parent = parent
            self.depth = depth
        }

        fileprivate func aliases(_ other: Self) -> Bool {
            bridged === other.bridged || (type(of: original) is AnyClass && type(of: other.original) is AnyClass && (original as AnyObject) === (other.original as AnyObject))
        }
    }

    public let error: any Error
    public let configuration: Configuration

    public init(error: any Error, configuration: Configuration) {
        self.error = error
        self.configuration = configuration
    }

    public init(error: any Error, causes: CausePolicy = .hoist, maximumDepth: Int = 2) { self.init(error: error, configuration: Configuration(causes: causes, maximumDepth: maximumDepth)) }

    public func causes(underlying: @escaping (Cause) -> [any Error] = \.underlyingErrors, stoppingAt matches: (any Error) -> Bool = { _ in false }) -> [Cause] {
        let root = Cause(error, parent: nil, depth: 0)
        let limit = max(0, configuration.maximumDepth)
        let initial = (nodes: [root], parents: 0..<1, stopped: matches(error))
        return withoutActuallyEscaping(matches) { predicate in
            sequence(first: initial) { level in
                let children = level.parents.lazy.flatMap { index in
                    let parent = level.nodes[index]
                    return underlying(parent).lazy.map { Cause($0, parent: index, depth: parent.depth + 1) }.filter { child in
                        !sequence(first: index, next: { level.nodes[$0].parent }).contains { child.aliases(level.nodes[$0]) }
                    }
                }
                let found = Array(
                    sequence(state: (children.makeIterator(), false)) { state -> (node: Cause, matched: Bool)? in
                        (state.1 ? nil : state.0.next()).map { child in
                            state.1 = predicate(child.original)
                            return (child, state.1)
                        }
                    })
                let nodes = level.nodes + found.lazy.map(\.node)
                return (nodes, level.nodes.endIndex..<nodes.endIndex, found.last?.matched == true)
            }.first { level in level.stopped || level.parents.isEmpty || level.nodes.last?.depth == limit }?.nodes ?? [root]
        }
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        let nodes = causes(
            underlying: { node in (node.original as? any ModuleError)?.reason.underlyingErrors ?? node.underlyingErrors }, stoppingAt: { configuration.causes == .hoist && $0 is any EncodableCause })
        switch (configuration.causes, nodes.last?.original as? any EncodableCause) {
        case (.hoist, let cause?): try cause.encode(to: encoder, message: nodes[0].bridged.localizedDescription)
        default: try encodeNode(at: nodes.startIndex, in: nodes, to: encoder)
        }
    }

    private func encodeNode(at index: Int, in nodes: [Cause], to encoder: any Encoder) throws(EncodingError) {
        let node = nodes[index]
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch node.original {
        case let cause as any EncodableCause: try EncodingError.converting(cause, at: encoder.codingPath) { try cause.encode(to: encoder) }
        case let failure as any ModuleError: try failure.encodeFields(to: encoder)
        default:
            try EncodingError.converting(node.bridged, at: encoder.codingPath) {
                try fields.encode(node.bridged.domain, forKey: .name)
                try fields.encode(node.bridged.localizedDescription, forKey: .message)
                try fields.encodeIfPresent(node.bridged.localizedRecoverySuggestion, forKey: .recoverySuggestion)
            }
        }
        try nodes.indices.dropFirst(index + 1).first { nodes[$0].parent == index }.map { child throws(EncodingError) in try encodeNode(at: child, in: nodes, to: fields.superEncoder(forKey: .cause)) }
    }
}

public struct EncodedResult<Success: Encodable & Sendable>: Encodable, Sendable {
    private enum CodingKeys: String, CodingKey { case error = "$error" }

    public let result: Result<Success, any Error>

    public init(_ result: Result<Success, some Error>) { self.result = result.mapError { error -> any Error in error } }

    public func encode(to encoder: any Encoder) throws(EncodingError) {
        try EncodingError.converting(self, at: encoder.codingPath) {
            switch result {
            case .success(let value):
                var container = encoder.singleValueContainer()
                try container.encode(value)
            case .failure(let error):
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(EncodedError(error: error), forKey: .error)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSError {
    public static func preservingCodingContext(_ error: any Error) -> NSError {
        let bridged = error as NSError
        let coding: (path: [any CodingKey], description: String, underlying: (any Error)?)? =
            switch error {
            case DecodingError.keyNotFound(let key, let context): (context.codingPath + [key], context.debugDescription, context.underlyingError)
            case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
                (context.codingPath, context.debugDescription, context.underlyingError)
            case EncodingError.invalidValue(_, let context): (context.codingPath, context.debugDescription, context.underlyingError)
            default: nil
            }
        return coding.map { detail in
            let keys = detail.path.map { key in key.intValue?.description ?? String(reflecting: key.stringValue) }
            let extra: [String: Any] = [
                NSLocalizedDescriptionKey: keys.isEmpty ? bridged.localizedDescription : "\(bridged.localizedDescription) at [\(keys.joined(separator: ", "))]",
                NSDebugDescriptionErrorKey: detail.description
            ].merging(EncodedError.userInfo(underlying: [detail.underlying].compactMap(\.self))) { _, value in value }
            return NSError(domain: bridged.domain, code: bridged.code, userInfo: bridged.userInfo.merging(extra) { _, value in value })
        } ?? bridged
    }
}
