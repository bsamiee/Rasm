import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case tag = "_tag"
    case success, failure, name, message, cause, causes
}

// --- [MODELS] --------------------------------------------------------------------------

package struct EncodedResult<Success: Encodable & Sendable>: Encodable, Sendable {
    let result: Result<Success, any Error>

    package init(_ result: Result<Success, some Error>) { self.result = result.mapError { error -> any Error in error } }

    package func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch result {
            case .success(let value):
                try fields.encode("Success", forKey: .tag)
                try fields.encode(value, forKey: .success)
            case .failure(let error):
                try fields.encode("Failure", forKey: .tag)
                try fields.encode(EncodedError(error: error), forKey: .failure)
        }
    }
}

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
            case 1:
                var nested = fields.nestedContainer(keyedBy: CodingKeys.self, forKey: .cause)
                try encodeForeign(underlying[0] as NSError, into: &nested)
            default:
                try fields.encode(underlying.map(Self.init(error:)), forKey: .causes)
        }
    }
}
