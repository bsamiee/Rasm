package import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case tag = "_tag"
    case name, message, recoverySuggestion, cause, causes, causesTruncated
}

// --- [MODELS] --------------------------------------------------------------------------

package struct ErrorCauses: Sendable {
    // --- [NODES]

    package struct Node: Sendable {
        fileprivate let original: any Error
        package let bridged: NSError
        package let parent: Int?
        fileprivate var children = 0..<0

        fileprivate init(_ error: any Error, parent: Int?) {
            original = error
            bridged = .preservingCodingContext(error)
            self.parent = parent
        }

        fileprivate func aliases(_ other: Self) -> Bool {
            bridged === other.bridged || (type(of: original) is AnyClass && type(of: other.original) is AnyClass && (original as AnyObject) === (other.original as AnyObject))
        }
    }

    private static let limit = 64
    package let nodes: [Node]
    package let isComplete: Bool

    package init(_ error: any Error) { self.init(error, stoppingAt: { _ in false }) }

    fileprivate init(_ error: any Error, stoppingAt matches: (any Error) -> Bool) {
        var nodes = [Node(error, parent: nil)]
        guard !matches(error) else {
            (self.nodes, isComplete) = (nodes, false)
            return
        }
        var parent = nodes.startIndex
        var complete = true
        traversal: while parent < nodes.endIndex {
            let start = nodes.endIndex
            for cause in nodes[parent].bridged.underlyingErrors {
                let child = Node(cause, parent: parent)
                guard !sequence(first: parent, next: { nodes[$0].parent }).contains(where: { child.aliases(nodes[$0]) }) else { continue }
                guard nodes.count < Self.limit else {
                    complete = false
                    break traversal
                }
                nodes.append(child)
                nodes[parent].children = start..<nodes.endIndex
                if matches(cause) {
                    complete = false
                    break traversal
                }
            }
            parent += 1
        }
        (self.nodes, isComplete) = (nodes, complete)
    }
}

package struct EncodedError: Encodable, Sendable {
    // --- [ERROR]

    let error: any Error

    package init(error: any Error) { self.error = error }

    // --- [ENCODING]

    package func encode(to encoder: any Encoder) throws {
        let causes = ErrorCauses(error, stoppingAt: { $0 is Unmatched })
        let nodes = causes.nodes
        if let miss = nodes.last?.original as? Unmatched {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(String(describing: Unmatched.self), forKey: .tag)
            try fields.encode(nodes[0].bridged.localizedDescription, forKey: .message)
            try miss.encode(to: encoder)
        } else {
            if !causes.isComplete {
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(true, forKey: .causesTruncated)
            }
            try Self.encode(nodes.startIndex, in: nodes, to: encoder)
        }
    }

    private static func encode(_ index: Int, in nodes: [ErrorCauses.Node], to encoder: any Encoder) throws {
        let node = nodes[index]
        var fields = encoder.container(keyedBy: CodingKeys.self)
        if let failure = node.original as? any ModuleError {
            try fields.encode(String(describing: type(of: failure)), forKey: .tag)
            try fields.encodeIfPresent(failure.recoverySuggestion, forKey: .recoverySuggestion)
            try failure.encode(to: encoder)
        } else {
            try fields.encode(node.bridged.domain, forKey: .name)
            try fields.encode(node.bridged.localizedDescription, forKey: .message)
            try fields.encodeIfPresent(node.bridged.localizedRecoverySuggestion, forKey: .recoverySuggestion)
        }
        switch node.children.count {
            case 0: break
            case 1: try Self.encode(node.children.lowerBound, in: nodes, to: fields.superEncoder(forKey: .cause))
            default:
                var children = fields.nestedUnkeyedContainer(forKey: .causes)
                for child in node.children { try Self.encode(child, in: nodes, to: children.superEncoder()) }
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

extension NSError {
    package static func preservingCodingContext(_ error: any Error) -> NSError {
        let bridged = error as NSError
        let path: [any CodingKey]
        let description: String
        let underlying: (any Error)?
        switch error {
            case DecodingError.keyNotFound(let key, let context):
                (path, description, underlying) = (context.codingPath + [key], context.debugDescription, context.underlyingError)
            case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
                (path, description, underlying) = (context.codingPath, context.debugDescription, context.underlyingError)
            case EncodingError.invalidValue(_, let context):
                (path, description, underlying) = (context.codingPath, context.debugDescription, context.underlyingError)
            default: return bridged
        }
        var info = bridged.userInfo
        let keys = path.map { key in key.intValue?.description ?? String(reflecting: key.stringValue) }
        info[NSLocalizedDescriptionKey] = keys.isEmpty ? bridged.localizedDescription : "\(bridged.localizedDescription) at [\(keys.joined(separator: ", "))]"
        info[NSDebugDescriptionErrorKey] = description
        if let underlying { info[NSUnderlyingErrorKey] = underlying }
        return NSError(domain: bridged.domain, code: bridged.code, userInfo: info)
    }
}
