// --- [OPERATIONS] ----------------------------------------------------------------------

extension SingleValueDecodingContainer {
    package func decodeIfMatching<Value: Decodable>(_: Value.Type) throws -> Value? {
        do { return try decode(Value.self) } catch DecodingError.typeMismatch { return nil }
    }
}
