import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case tag = "_tag"
    case name, message, cause, causes
}

// --- [MODELS] --------------------------------------------------------------------------

package struct EncodedError: Encodable, Sendable {
    private static let maxDepth = 64

    let error: any Error
    let depth: Int

    package init(error: any Error) {
        self.init(error: error, depth: 0)
    }

    private init(error: any Error, depth: Int) {
        (self.error, self.depth) = (error, depth)
    }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch (Self.firstUnmatched(in: error), error) {
            case (let miss?, _):
                try fields.encode(String(describing: Unmatched.self), forKey: .tag)
                try fields.encode(error.localizedDescription, forKey: .message)
                try miss.encode(to: encoder)
            case (nil, let failure as any ModuleError):
                try fields.encode(String(describing: type(of: error)), forKey: .tag)
                try failure.encode(to: encoder)
            case (nil, _):
                try Self.encodeForeign(error as NSError, into: &fields, depth: depth)
        }
    }

    private static func firstUnmatched(in root: any Error) -> Unmatched? {
        var queue: [any Error] = [root]
        var visited: Set<ObjectIdentifier> = []
        var index = 0
        while index < queue.count, index < maxDepth {
            let current = queue[index]
            index += 1
            if let miss = current as? Unmatched { return miss }
            if type(of: current) is NSError.Type, !visited.insert(ObjectIdentifier(current as NSError)).inserted { continue }
            queue.append(contentsOf: (current as NSError).underlyingErrors)
        }
        return nil
    }

    private static func encodeForeign(_ bridged: NSError, into fields: inout KeyedEncodingContainer<CodingKeys>, depth: Int) throws {
        try fields.encode(bridged.domain, forKey: .name)
        try fields.encode(bridged.localizedDescription, forKey: .message)
        guard depth < maxDepth else { return }
        let underlying = bridged.underlyingErrors
        switch underlying.count {
            case 0: break
            case 1: try fields.encode(Self(error: underlying[0], depth: depth + 1), forKey: .cause)
            default: try fields.encode(underlying.map { cause in Self(error: cause, depth: depth + 1) }, forKey: .causes)
        }
    }
}
