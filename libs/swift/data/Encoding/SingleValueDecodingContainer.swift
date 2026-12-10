// --- [OPERATIONS] ----------------------------------------------------------------------

extension SingleValueDecodingContainer {
    public func decodeIfMatching<Value: Decodable>(_: Value.Type) throws -> Value? {
        switch Result(catching: { try decode(Value.self) }) {
            case .success(let value): value
            case .failure(DecodingError.typeMismatch(_, let context)) where context.codingPath.count == codingPath.count: nil
            case .failure(let error): throw error
        }
    }
}
