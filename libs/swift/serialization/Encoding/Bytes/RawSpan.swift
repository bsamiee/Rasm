// --- [OPERATIONS] ----------------------------------------------------------------------

extension RawSpan {
    public func loadUnaligned<Value: ConvertibleFromBytes>(fromByteOffset offset: Int?, as _: Value.Type) -> Value? {
        switch offset {
        case let offset? where offset >= 0 && offset <= byteCount - MemoryLayout<Value>.size: load(fromByteOffset: offset, as: Value.self)
        default: nil
        }
    }
}
