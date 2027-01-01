public import CasePaths
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup public enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case integer(Int128)
    case unsignedInteger(UInt128)
    case number(Double)
    case decimal(Decimal)
    case string(String)
    case array([Self])
    case object([String: Self])

    @TaskLocal public static var maximumDepth: Int = 128

    public init(from decoder: any Decoder) throws(any Error) {
        let value = try decoder.singleValueContainer()
        self =
            try value.decodeNil()
            ? .null : value.decodeIfMatching(String.self).map(Self.string) ?? Self.number(in: value) ?? value.decodeIfMatching(Bool.self).map(Self.bool) ?? Self.container(in: value)
    }

    public var double: Double? {
        switch self {
        case .integer(let value): Double(value)
        case .unsignedInteger(let value): Double(value)
        case .number(let value): value
        case .decimal(let value): (value as NSNumber).doubleValue
        case .null, .bool, .string, .array, .object: nil
        }
    }

    public func whole<Word: FixedWidthInteger>(as _: Word.Type = Word.self) -> Word? {
        switch self {
        case .integer(let value): Word(exactly: value)
        case .unsignedInteger(let value): Word(exactly: value)
        case .number(let value): Word(exactly: value)
        case .decimal(let value) where value.isFinite:
            value.coefficient.scaled(by: UInt128(Decimal.radix), exponent: value.exponent).flatMap { magnitude in
                switch value.sign {
                case .plus: Word(exactly: magnitude)
                case .minus where magnitude == Int128.min.magnitude: Word(exactly: Int128.min)
                case .minus: Int128(exactly: magnitude).flatMap { Word(exactly: -$0) }
                }
            }
        case .null, .bool, .decimal, .string, .array, .object: nil
        }
    }

    public subscript(name: String) -> Self? { self.object?[name] }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value):
            switch (Int64(exactly: value), UInt64(exactly: value)) {
            case (let value?, _): try container.encode(value)
            case (nil, let value?): try container.encode(value)
            case (nil, nil): try container.encode(value)
            }
        case .unsignedInteger(let value):
            switch UInt64(exactly: value) {
            case let narrow?: try container.encode(narrow)
            case nil: try container.encode(value)
            }
        case .number(let value): try container.encode(value)
        case .decimal(let value) where value.isFinite: try container.encode(value)
        case .decimal: try container.encode(Double.nan)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    package static func number(in value: some SingleValueDecodingContainer) throws(any Error) -> Self? {
        func word<Word: FixedWidthInteger & Decodable>(_ type: Word.Type) -> Int128? { (try? value.decode(type)).flatMap { Int128(exactly: $0) } }
        func integer() -> Self? { (word(Int64.self) ?? word(UInt64.self) ?? word(Int128.self)).map(Self.integer) ?? (try? value.decode(UInt128.self)).map(Self.unsignedInteger) }
        return try value.decodeIfMatching(Double.self).map { number in
            let decimal = try? value.decode(Decimal.self)
            let integral = decimal.map { $0.exponent >= 0 } ?? (number.rounded(.towardZero) == number)
            return switch (integral ? integer() : nil, decimal) {
            case (let integer?, _): integer
            case (nil, let exact?) where exact.isFinite && exact != Decimal(string: number.description): .decimal(exact)
            default: .number(number)
            }
        }
    }

    private static func container(in value: some SingleValueDecodingContainer) throws(any Error) -> Self {
        try DecodingError.require(value.codingPath.count < maximumDepth, .dataCorrupted(.init(codingPath: value.codingPath, debugDescription: "JSON nests deeper than \(maximumDepth) levels")))
        return try value.decodeIfMatching([String: Self].self).map(Self.object) ?? .array(value.decode([Self].self))
    }
}

// --- [NUMBERS]

extension Decimal { fileprivate var coefficient: UInt128 { unsafe unsafeBitCast(_mantissa, to: UInt128.self) } }

extension UInt128 {
    fileprivate func scaled(by factor: Self, exponent: Int) -> Self? {
        switch exponent {
        case 0: return self
        case ..<0:
            let (quotient, remainder) = quotientAndRemainder(dividingBy: factor)
            return remainder == 0 ? quotient.scaled(by: factor, exponent: exponent + 1) : nil
        default:
            let (product, overflow) = multipliedReportingOverflow(by: factor)
            return overflow ? nil : product.scaled(by: factor, exponent: exponent - 1)
        }
    }
}

extension BinaryFloatingPoint {
    package init?(exactly value: JSONValue) {
        switch value {
        case .integer(let word): self.init(exactly: word)
        case .unsignedInteger(let word): self.init(exactly: word)
        case .number(let real): self.init(exactly: real)
        case .decimal(let number) where number.isZero: self.init(0)
        case .decimal(let number) where number.isFinite:
            let digits = number.coefficient
            let shift = digits.trailingZeroBitCount
            let power = Exponent(exactly: number.exponent + shift)
            let units = (digits >> shift).scaled(by: UInt128(Decimal.radix / Self.radix), exponent: number.exponent).flatMap(Self.init(exactly:))
            switch (power, units) {
            case (let power?, let units?) where power >= Self.leastNonzeroMagnitude.exponent && power <= Self.greatestFiniteMagnitude.exponent - units.exponent:
                self.init(sign: number.sign, exponent: power, significand: units)
            default: return nil
            }
        case .null, .bool, .decimal, .string, .array, .object: return nil
        }
    }
}

// --- [CONVERSION]

extension JSONValue {
    public init(encoding value: some Encodable, using encoder: JSONEncoder = JSONEncoder()) throws(CodingError) {
        self = try CodingError.catching(JSONDecoder().decode(Self.self, from: encoder.encode(value)), as: CodingError.init(classifying:))
    }

    public func decoded<Value: Decodable>(as type: Value.Type = Value.self, using decoder: JSONDecoder = JSONDecoder()) throws(CodingError) -> Value {
        try CodingError.catching(decoder.decode(type, from: JSONEncoder().encode(self)), as: CodingError.init(classifying:))
    }
}

// --- [FOUNDATION]

extension JSONValue {
    public init(_ number: NSNumber) {
        self =
            switch CFGetTypeID(number) {
            case CFBooleanGetTypeID(): .bool(number.boolValue)
            case _ where number is NSDecimalNumber: .decimal(number.decimalValue)
            case _ where CFNumberIsFloatType(number): .number(number.doubleValue)
            default: .integer(Int64(exactly: number).map { Int128($0) } ?? Int128(number.uint64Value))
            }
    }

    public init(foundation value: Any) throws(CodingError) { self = try Self.converted(value, at: []) }

    private static func converted(_ value: Any, at path: [any CodingKey]) throws(CodingError) -> Self {
        func refusal(_ description: String) -> CodingError { .encoding(.invalidValue(value, .init(codingPath: path, debugDescription: description))) }
        func nested(_ value: Any, under key: some CodingKeyRepresentable) throws(CodingError) -> Self { try converted(value, at: path + [key.codingKey]) }
        return switch value {
        case is NSNull: .null
        case let number as NSNumber where !number.doubleValue.isFinite: throw refusal("JSON requires a finite number")
        case let number as NSNumber: Self(number)
        case let text as String: .string(text)
        case let date as Date: .string(date.formatted(.fractionalISO8601))
        case let data as Data: .string(data.base64EncodedString())
        case is [Any] where path.count >= maximumDepth, is [String: Any] where path.count >= maximumDepth: throw refusal("JSON nests deeper than \(maximumDepth) levels")
        case let items as [Any]: .array(try items.enumerated().map { index, item throws(CodingError) in try nested(item, under: index) })
        case let fields as [String: Any]: .object(try fields.mapKeyedValues { name, field throws(CodingError) in try nested(field, under: name) })
        default: throw refusal("JSON holds no \(type(of: value))")
        }
    }
}

// --- [MERGE_PATCH]

extension JSONValue {
    public func applying(_ patch: Self) -> Self {
        switch patch {
        case .object(let edits):
            let original = self.object ?? [:]
            let changes = edits.lazy.filter { $0.value != .null }.map { key, value in (key, (original[key] ?? .null).applying(value)) }
            return .object(original.filter { edits[$0.key] != .null }.merging(changes) { _, replacement in replacement })
        default: return patch
        }
    }

    public func patch(to target: Self, comparingValuesBy equivalent: (Self, Self) -> Bool = { lhs, rhs in lhs == rhs }) throws(CodingError) -> Self? {
        switch target {
        case .object(let edited):
            let fields = self.object
            let original = fields ?? [:]
            let changes = try edited.compactMapKeyedValues { key, value throws(CodingError) -> Self? in
                switch (original[key], value) {
                case (.null, .null): nil
                case (_, .null): throw .nullInMergePatch
                case (nil, _): try Self.null.patch(to: value)
                case (let previous?, _): try previous.patch(to: value, comparingValuesBy: equivalent)
                }
            }
            let edits = changes.merging(original.keys.lazy.filter { edited[$0] == nil }.map { ($0, Self.null) }) { _, deletion in deletion }
            return edits.isEmpty && fields != nil ? nil : .object(edits)
        default: return equivalent(self, target) ? nil : target
        }
    }
}
