// --- [OPERATIONS] ----------------------------------------------------------------------

extension FixedWidthInteger where Self: ConvertibleToBytes {
    package func bytes(_ order: ByteOrder) -> [UInt8] {
        let ascending = (0..<MemoryLayout<Self>.size).map { index in UInt8(truncatingIfNeeded: self >> (index * UInt8.bitWidth)) }
        return order == .bigEndian ? ascending.reversed() : ascending
    }
}

extension RawSpan {
    public func loadUnaligned<Value: ConvertibleFromBytes>(fromByteOffset offset: Int?, as type: Value.Type) -> Value? { read(at: offset) { load(fromByteOffset: $0, as: type) } }

    public func loadUnaligned<Value: ConvertibleFromBytes & FixedWidthInteger>(fromByteOffset offset: Int?, as type: Value.Type, _ byteOrder: ByteOrder) -> Value? {
        read(at: offset) { load(fromByteOffset: $0, as: type, byteOrder) }
    }

    private func read<Value: ConvertibleFromBytes>(at offset: Int?, _ load: (Int) -> Value) -> Value? {
        offset.flatMap { position in position >= 0 && position <= byteCount - MemoryLayout<Value>.size ? load(position) : nil }
    }
}
