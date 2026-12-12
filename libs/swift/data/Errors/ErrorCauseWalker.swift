public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct ErrorCauseWalker: Encodable, Sendable {
    // --- [TYPES]

    private enum CodingKeys: CodingKey { case name, message, recoverySuggestion, cause }

    // --- [CONSTANTS]

    public static let maxDepth = 2

    // --- [NODES]

    public struct Node: Sendable {
        public let original: any Error
        public let bridged: NSError
        public let parent: Int?
        public let depth: Int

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

    // --- [WALK]

    public let nodes: [Node]

    public init(_ error: any Error, stoppingAt matches: (any Error) -> Bool = { _ in false }) {
        let root = Node(error, parent: nil, depth: 0)
        let initial = (nodes: [root], parents: 0..<1, stopped: matches(root.original))
        nodes =
            (0..<Self.maxDepth).reduce(initial) { level, _ in
                guard !level.stopped, !level.parents.isEmpty else { return level }
                let candidates = level.parents.lazy.flatMap { parentIndex -> [Node] in
                    let parent = level.nodes[parentIndex]
                    let ancestors = Array(sequence(first: parentIndex, next: { index in level.nodes[index].parent }))
                    return parent.bridged.underlyingErrors.map { cause in Node(cause, parent: parentIndex, depth: parent.depth + 1) }.filter { child in
                        !ancestors.contains { ancestorIndex in child.aliases(level.nodes[ancestorIndex]) }
                    }
                }
                let collected: [(node: Node, matched: Bool)] = withoutActuallyEscaping(matches) { predicate in
                    Array(
                        sequence(state: (iterator: candidates.makeIterator(), stopped: false)) { state -> (node: Node, matched: Bool)? in
                            guard !state.stopped, let candidate = state.iterator.next() else { return nil }
                            state.stopped = predicate(candidate.original)
                            return (candidate, state.stopped)
                        })
                }
                let updated = level.nodes + collected.map(\.node)
                return (updated, level.nodes.endIndex..<updated.endIndex, collected.last?.matched ?? false)
            }.nodes
    }

    public func firstChild(of index: Int) -> Int? { nodes.indices.dropFirst(index + 1).first { candidate in nodes[candidate].parent == index } }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws { try encodeNode(at: nodes.startIndex, to: encoder) }

    private func encodeNode(at index: Int, to encoder: any Encoder) throws {
        let node = nodes[index]
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch node.original {
        case let miss as SearchError: try miss.encode(to: encoder)
        case let failure as any ModuleError: try failure.encodeFields(to: encoder)
        default:
            try fields.encode(node.bridged.domain, forKey: .name)
            try fields.encode(node.bridged.localizedDescription, forKey: .message)
            try fields.encodeIfPresent(node.bridged.localizedRecoverySuggestion, forKey: .recoverySuggestion)
        }
        if let child = firstChild(of: index) { try encodeNode(at: child, to: fields.superEncoder(forKey: .cause)) }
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
            ].merging(detail.underlying.map { underlying in [NSUnderlyingErrorKey: underlying] } ?? [:]) { _, value in value }
            return NSError(domain: bridged.domain, code: bridged.code, userInfo: bridged.userInfo.merging(extra) { _, value in value })
        } ?? bridged
    }
}
