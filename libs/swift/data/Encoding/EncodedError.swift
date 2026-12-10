import Errors
import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: CodingKey {
    case name, message, recoverySuggestion, cause
}

// --- [MODELS] --------------------------------------------------------------------------

public struct EncodedError: Encodable, Sendable {
    // --- [ERROR]

    public let error: any Error

    public init(error: any Error) { self.error = error }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws {
        let walker = ErrorCauseWalker(error, stoppingAt: { cause in cause is SearchError })
        if let miss = walker.nodes.last?.original as? SearchError {
            try miss.encode(to: encoder, message: walker.nodes[0].bridged.localizedDescription)
        } else {
            try Self.encode(walker.nodes.startIndex, in: walker, to: encoder)
        }
    }

    private static func encode(_ index: Int, in walker: ErrorCauseWalker, to encoder: any Encoder) throws {
        let node = walker.nodes[index]
        if let failure = node.original as? any ModuleError {
            try failure.encode(to: encoder)
        } else {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(node.bridged.domain, forKey: .name)
            try fields.encode(node.bridged.localizedDescription, forKey: .message)
            try fields.encodeIfPresent(node.bridged.localizedRecoverySuggestion, forKey: .recoverySuggestion)
        }
        if let child = walker.firstChild(of: index) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try Self.encode(child, in: walker, to: fields.superEncoder(forKey: .cause))
        }
    }
}
