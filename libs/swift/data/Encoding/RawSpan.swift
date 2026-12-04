// --- [OPERATIONS] ----------------------------------------------------------------------

extension RawSpan {
    package func loadUnaligned<Value: BitwiseCopyable>(fromByteOffset offset: Int?, as _: Value.Type) -> Value? {
        guard let offset, offset >= 0, MemoryLayout<Value>.size <= byteCount - offset else { return nil }
        return unsafe unsafeLoadUnaligned(fromByteOffset: offset, as: Value.self)
    }
}
