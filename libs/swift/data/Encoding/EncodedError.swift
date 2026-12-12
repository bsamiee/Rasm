internal import Errors
internal import Foundation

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
                case .hoist: cause is SearchError
                case .nest: false
                }
            })
        switch (search, walker.nodes.last?.original as? SearchError) {
        case (.hoist, let miss?): try miss.encode(to: encoder, message: walker.nodes[0].bridged.localizedDescription)
        case (.hoist, nil), (.nest, _): try walker.encode(to: encoder)
        }
    }
}
