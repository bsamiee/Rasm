// --- [OPERATIONS] ----------------------------------------------------------------------

extension RawSpan {
    public func loadUnaligned<Value: ConvertibleFromBytes>(fromByteOffset offset: Int?, as _: Value.Type) -> Value? {
        guard let offset, offset >= 0, MemoryLayout<Value>.size <= byteCount - offset else { return nil }
        return load(fromByteOffset: offset, as: Value.self)
    }
}
