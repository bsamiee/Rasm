internal import Errors
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: CodingKey {
    case name, message, recoverySuggestion, cause
}

// --- [MODELS] --------------------------------------------------------------------------

public struct EncodedError: Encodable, Sendable {
    // --- [ERROR]

    public enum SearchHandling: Sendable { case hoist, nest }

    public let error: any Error
    private let search: SearchHandling

    public init(error: any Error, search: SearchHandling = .hoist) {
        self.error = error
        self.search = search
    }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws {
        let walker = ErrorCauseWalker(
            error,
            stoppingAt: { cause in
                switch search {
                    case .hoist: cause is any HoistableError
                    case .nest: false
                }
            },
        )
        switch (search, walker.nodes.last?.original as? any HoistableError) {
            case (.hoist, let miss?):
                try miss.encode(to: encoder, message: walker.nodes[0].bridged.localizedDescription)
            case (.hoist, nil), (.nest, _):
                try Self.encodeCauses(in: walker, to: encoder)
        }
    }

    private static func encodeCauses(in walker: ErrorCauseWalker, to encoder: any Encoder) throws {
        var target = encoder
        var index = walker.nodes.startIndex
        while true {
            let node = walker.nodes[index]
            switch node.original {
                case let miss as any HoistableError:
                    try miss.encode(to: target)
                    return
                case let failure as any ModuleError:
                    try failure.encode(to: target)
                default:
                    var fields = target.container(keyedBy: CodingKeys.self)
                    try fields.encode(node.bridged.domain, forKey: .name)
                    try fields.encode(node.bridged.localizedDescription, forKey: .message)
                    try fields.encodeIfPresent(node.bridged.localizedRecoverySuggestion, forKey: .recoverySuggestion)
            }
            guard let child = walker.firstChild(of: index) else { return }
            var fields = target.container(keyedBy: CodingKeys.self)
            target = fields.superEncoder(forKey: .cause)
            index = child
        }
    }
}
