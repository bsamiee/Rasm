// --- [OPERATIONS] ----------------------------------------------------------------------

extension SingleValueDecodingContainer {
    public func decodeIfMatching<Value: Decodable>(_: Value.Type) throws -> Value? {
        do {
            return try decode(Value.self)
        } catch DecodingError.typeMismatch(_, let context) where context.codingPath.count == codingPath.count {
            return nil
        }
    }
}
