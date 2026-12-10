public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct ErrorCauseWalker: Sendable {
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
        nodes = Self.walk(
            collected: [root],
            parentIndices: 0..<1,
            remainingDepth: Self.maxDepth,
            stopped: matches(root.original),
            stoppingAt: matches,
        )
    }

    public func firstChild(of index: Int) -> Int? {
        nodes.indices.dropFirst(index + 1).first { candidate in nodes[candidate].parent == index }
    }

    private static func walk(
        collected: [Node],
        parentIndices: Range<Int>,
        remainingDepth: Int,
        stopped: Bool,
        stoppingAt matches: (any Error) -> Bool,
    ) -> [Node] {
        guard !stopped, remainingDepth > 0, !parentIndices.isEmpty else { return collected }
        let candidates = parentIndices.lazy.flatMap { parentIndex in
            let parent = collected[parentIndex]
            let ancestors = Array(sequence(first: parentIndex, next: { index in collected[index].parent }))
            return parent.bridged.underlyingErrors.lazy
                .map { cause in Node(cause, parent: parentIndex, depth: parent.depth + 1) }
                .filter { child in !ancestors.contains { ancestorIndex in child.aliases(collected[ancestorIndex]) } }
        }
        func takeLevel() -> (nodes: [Node], matched: Bool) {
            var nodes: [Node] = []
            for candidate in candidates {
                nodes.append(candidate)
                if matches(candidate.original) { return (nodes, true) }
            }
            return (nodes, false)
        }
        let level = takeLevel()
        let nextStart = collected.endIndex
        let updated = collected + level.nodes
        return walk(
            collected: updated,
            parentIndices: nextStart..<updated.endIndex,
            remainingDepth: remainingDepth - 1,
            stopped: level.matched,
            stoppingAt: matches,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSError {
    public static func preservingCodingContext(_ error: any Error) -> NSError {
        let bridged = error as NSError
        let coding: (path: [any CodingKey], description: String, underlying: (any Error)?)? =
            switch error {
                case DecodingError.keyNotFound(let key, let context):
                    (context.codingPath + [key], context.debugDescription, context.underlyingError)
                case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
                    (context.codingPath, context.debugDescription, context.underlyingError)
                case EncodingError.invalidValue(_, let context):
                    (context.codingPath, context.debugDescription, context.underlyingError)
                default:
                    nil
            }
        return coding.map { detail in
            let keys = detail.path.map { key in key.intValue?.description ?? String(reflecting: key.stringValue) }
            let extra: [String: Any] = [
                NSLocalizedDescriptionKey: keys.isEmpty ? bridged.localizedDescription : "\(bridged.localizedDescription) at [\(keys.joined(separator: ", "))]",
                NSDebugDescriptionErrorKey: detail.description,
            ]
            .merging(detail.underlying.map { underlying in [NSUnderlyingErrorKey: underlying] } ?? [:]) { _, value in value }
            return NSError(domain: bridged.domain, code: bridged.code, userInfo: bridged.userInfo.merging(extra) { _, value in value })
        } ?? bridged
    }
}
