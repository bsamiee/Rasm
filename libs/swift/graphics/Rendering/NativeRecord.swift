internal import Encoding
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeRecord: ListedRecord, Codable, Editable, Equatable { init() }

private struct RecordMember: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue _: Int) { nil }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

package func identical<Value: BitwiseCopyable>(_ left: Value, _ right: Value) -> Bool { withUnsafeBytes(of: left) { lhs in withUnsafeBytes(of: right) { rhs in unsafe lhs.elementsEqual(rhs) } } }

extension NativeRecord { public static var listing: String { "[]" } }

extension NativeRecord where Self: BitwiseCopyable {
    private var bytes: [UInt8] { withUnsafeBytes(of: self) { bytes in unsafe Array(bytes) } }

    public static func == (left: Self, right: Self) -> Bool {
        let (one, other) = (left.bytes, right.bytes)
        return one == other || RecordLayout(of: Self.self).fields.allSatisfy { field in one[field.place] == other[field.place] }
    }

    // --- [DOCUMENTS]

    private static var members: OrderedDictionary<String, [RecordLayout.Number]> {
        OrderedDictionary(RecordLayout(of: Self.self).fields.compactMap { field in field.number.map { number in (field.name, [number]) } }, uniquingKeysWith: +)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        self.init()
        let members = Self.members
        let stated = try decoder.container(keyedBy: RecordMember.self)
        try stated.allKeys.forEach { key throws(any Error) in
            let numbers = try stated.decode([JSONValue].self, forKey: key)
            switch members[key.stringValue] {
            case let places? where places.count == numbers.count:
                try zip(places, numbers).forEach { place, number throws(any Error) in
                    switch number.stated.flatMap({ value in place.holds(value) ? value : nil }) {
                    case let value?: withUnsafeMutableBytes(of: &self) { record in unsafe place.store(value, in: record) }
                    case nil: throw DecodingError.dataCorruptedError(forKey: key, in: stated, debugDescription: "\(key.stringValue) of \(Self.self) cannot hold \(number)")
                    }
                }
            case let places?: throw DecodingError.dataCorruptedError(forKey: key, in: stated, debugDescription: "\(key.stringValue) of \(Self.self) holds \(places.count) numbers")
            case nil: throw DecodingError.dataCorruptedError(forKey: key, in: stated, debugDescription: "\(Self.self) has no number named \(key.stringValue)")
            }
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let (bytes, plain) = (bytes, Self().bytes)
        var stated = encoder.container(keyedBy: RecordMember.self)
        try Self.members.filter { _, places in places.contains { number in bytes[number.place] != plain[number.place] } }.forEach { name, places throws(any Error) in
            try stated.encode(places.map { number in bytes.withUnsafeBytes { record in unsafe number.stated(in: record) } }, forKey: RecordMember(stringValue: name))
        }
    }
}

extension RecordLayout.Number {
    @unsafe fileprivate func stated(in record: UnsafeRawBufferPointer) -> JSONValue {
        let value = unsafe shown(value(in: record))
        return switch (isReal, value.isFinite) {
        case (false, _): .integer(Int128(value))
        case (true, true): .number(value)
        case (true, false): .string(value.description)
        }
    }
}

extension JSONValue {
    fileprivate var stated: Double? {
        switch self {
        case .string(let text): Double(text)
        case .null, .bool, .integer, .unsignedInteger, .number, .array, .object: double
        }
    }
}
