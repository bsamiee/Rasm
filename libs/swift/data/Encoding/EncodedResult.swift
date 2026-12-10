// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case error = "$error"
}

// --- [MODELS] --------------------------------------------------------------------------

public struct EncodedResult<Success: Encodable & Sendable>: Encodable, Sendable {
    public let result: Result<Success, any Error>

    public init(_ result: Result<Success, some Error>) { self.result = result.mapError { error -> any Error in error } }

    public func encode(to encoder: any Encoder) throws {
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
