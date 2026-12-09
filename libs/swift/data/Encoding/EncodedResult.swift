// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case error = "$error"
}

// --- [MODELS] --------------------------------------------------------------------------

package struct EncodedResult<Success: Encodable & Sendable>: Encodable, Sendable {
    let result: Result<Success, any Error>

    package init(_ result: Result<Success, some Error>) { self.result = result.mapError { error -> any Error in error } }

    package func encode(to encoder: any Encoder) throws {
        switch result {
            case .success(let value):
                try value.encode(to: encoder)
            case .failure(let error):
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(EncodedError(error: error), forKey: .error)
        }
    }
}
