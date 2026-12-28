internal import Encoding
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeRecord: BitwiseCopyable, Codable, Editable, Equatable { init() }

private struct RecordMember: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { withUnsafeBytes(of: left) { lhs in withUnsafeBytes(of: right) { rhs in unsafe lhs.elementsEqual(rhs) } } }

extension NativeRecord {
    private var bytes: [UInt8] { withUnsafeBytes(of: self) { bytes in unsafe Array(bytes) } }

    public static func == (left: Self, right: Self) -> Bool {
        let (one, other) = (left.bytes, right.bytes)
        return one == other || RecordLayout(of: Self.self).fields.allSatisfy { field in one[field.place] == other[field.place] }
    }

    // --- [DOCUMENTS]

    private static var members: OrderedDictionary<String, [RecordLayout.Field]> { OrderedDictionary(grouping: RecordLayout(of: Self.self).fields.filter(\.isStored), by: \.name) }

    public init(from decoder: any Decoder) throws(any Error) {
        self.init()
        let members = Self.members
        let stated = try decoder.container(keyedBy: RecordMember.self)
        try stated.allKeys.forEach { key throws(any Error) in
            let numbers = try stated.decode([JSONValue].self, forKey: key)
            switch members[key.stringValue] {
            case let fields? where fields.count == numbers.count:
                try zip(fields, numbers).forEach { field, number throws(any Error) in
                    switch field.bytes(of: number) {
                    case let bytes?: withUnsafeMutableBytes(of: &self) { record in unsafe record[field.place].copyBytes(from: bytes) }
                    case nil: throw DecodingError.dataCorruptedError(forKey: key, in: stated, debugDescription: "\(key.stringValue) of \(Self.self) cannot hold \(number)")
                    }
                }
            case let fields?: throw DecodingError.dataCorruptedError(forKey: key, in: stated, debugDescription: "\(key.stringValue) of \(Self.self) holds \(fields.count) numbers")
            case nil: throw DecodingError.dataCorruptedError(forKey: key, in: stated, debugDescription: "\(Self.self) has no number named \(key.stringValue)")
            }
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let (bytes, plain) = (bytes, Self().bytes)
        var stated = encoder.container(keyedBy: RecordMember.self)
        try Self.members.filter { _, fields in fields.contains { field in bytes[field.place] != plain[field.place] } }.forEach { name, fields throws(any Error) in
            try stated.encode(fields.map { field in field.number(in: bytes) }, forKey: RecordMember(stringValue: name))
        }
    }
}

extension RecordLayout.Field {
    fileprivate var place: Range<Int> { offset..<(offset + length) }
    fileprivate var isStored: Bool { scalar == .real || scalar == .integer && length < MemoryLayout<UInt64>.size }

    fileprivate func number(in record: [UInt8]) -> JSONValue {
        let bits = record[place].reversed().reduce(UInt64.zero) { bits, byte in bits << 8 | UInt64(byte) }
        func stated(_ number: some BinaryFloatingPoint & LosslessStringConvertible) -> JSONValue {
            number.isFinite ? .number(Double(number.description) ?? Double(number)) : .string(number.description)
        }
        return switch (scalar, length) {
        case (.real, 2): stated(Float16(bitPattern: UInt16(bits)))
        case (.real, 4): stated(Float(bitPattern: UInt32(bits)))
        case (.real, _): stated(Double(bitPattern: bits))
        default: .unsignedInteger(UInt128(bits))
        }
    }

    fileprivate func bytes(of number: JSONValue) -> [UInt8]? {
        let value: Double? =
            switch number {
            case .string(let text): Double(text)
            case .null, .bool, .integer, .unsignedInteger, .number, .array, .object: number.double
            }
        let bits: UInt64? = value.flatMap { value in
            switch (scalar, length) {
            case (.real, 2): UInt64(Float16(value).bitPattern)
            case (.real, 4): UInt64(Float(value).bitPattern)
            case (.real, _): value.bitPattern
            default: UInt64(exactly: value).flatMap { bits in bits >> (8 * length) == 0 ? bits : nil }
            }
        }
        return bits.map { bits in (0..<length).map { place in UInt8(truncatingIfNeeded: bits >> (8 * place)) } }
    }
}
