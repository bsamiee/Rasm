import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case tag = "_tag"
    case name, message, cause, causes
}

// --- [MODELS] --------------------------------------------------------------------------

package struct EncodedError: Encodable {
    let error: any Error

    package init(error: any Error) { self.error = error }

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
                try Self.encodeForeign(error as NSError, into: &fields)
        }
    }

    private static func firstUnmatched(in root: any Error) -> Unmatched? {
        var queue: [any Error] = [root]
        var index = 0
        while index < queue.count {
            let current = queue[index]
            index += 1
            if let miss = current as? Unmatched { return miss }
            queue.append(contentsOf: (current as NSError).underlyingErrors)
        }
        return nil
    }

    private static func encodeForeign(_ bridged: NSError, into fields: inout KeyedEncodingContainer<CodingKeys>) throws {
        try fields.encode(bridged.domain, forKey: .name)
        try fields.encode(bridged.localizedDescription, forKey: .message)
        let underlying = bridged.underlyingErrors
        switch underlying.count {
            case 0: break
            case 1: try fields.encode(Self(error: underlying[0]), forKey: .cause)
            default: try fields.encode(underlying.map(Self.init(error:)), forKey: .causes)
        }
    }
}
