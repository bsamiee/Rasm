// --- [TYPES] ---------------------------------------------------------------------------

private enum CodingKeys: String, CodingKey {
    case tag = "_tag"
    case success, failure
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
