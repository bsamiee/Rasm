internal import Encoding
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import ParametersLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ListedRecord: Ranged where Frame == Void { static var storage: RecordStorage<Self> { get } }

extension ListedRecord {
    public static var layout: RecordLayout { storage.layout }
    public static var parameters: OrderedDictionary<String, RecordParameter> { layout.parameters }

    public var held: Self { Self.storage.answered(self).held }

    public func refusals(in _: Void) -> [RenderingError.Refusal] { Self.storage.answered(self).refusals }

    public static func parameter<Value>(_ member: KeyPath<Self, Value>) -> RecordParameter? { lane(member)?.parameter }

    public static func held<Number: BinaryFloatingPoint, Value>(_ number: Number, at member: KeyPath<Self, Value>) -> Number {
        lane(member).map { lane in min(max(number, Number(lane.limits.lowerBound)), Number(lane.limits.upperBound)) } ?? number
    }

    public static func refusals<Value>(of number: some BinaryFloatingPoint, at member: KeyPath<Self, Value>) -> [RenderingError.Refusal] {
        [lane(member).flatMap { lane in lane.refusal(of: Double(number), in: String(describing: Self.self)) }].compactMap(\.self)
    }

    private static func lane<Value>(_ member: KeyPath<Self, Value>) -> RecordLayout.Field? {
        let lanes = layout.lanes(at: member)
        let first = lanes.first
        return lanes.dropFirst().allSatisfy { lane in lane.parameter?.name == first?.parameter?.name } ? first : nil
    }
}

@MemberwiseInit(.package) public struct RecordParameter: Equatable, Sendable {
    public enum Kind: String, Decodable, Sendable { case number, color, choice, part, picture, guide, response, rows, entry, surface, word, field }

    @MemberwiseInit(.package) public struct Case: Equatable, Sendable {
        public let name: String
        public let title: String
        public let meaning: String?
        public let value: Int128
    }

    public let name: String
    public let title: String
    public let meaning: String
    public let subject: String?
    public let kind: Kind
    public let unit: parameter_unit
    public let code: String
    public let isWhole: Bool
    public let isSeed: Bool
    public let limits: ClosedRange<Double>
    public let usual: ClosedRange<Double>
    public let cases: [Case]
    @Init(default: nil) package let mask: Int128?
    @Init(default: nil) package let integerLimits: ClosedRange<Int128>?

    public var isCombined: Bool { mask != nil }
}

extension RecordParameter.Case: Decodable {
    private enum Key: String, CodingKey { case name, title, meaning, value }

    public init(from decoder: any Decoder) throws(any Error) {
        let row = try decoder.container(keyedBy: Key.self)
        let stated = try row.decode(JSONValue.self, forKey: .value)
        try self.init(
            name: row.decode(forKey: .name), title: row.decode(forKey: .title), meaning: row.decodeIfPresent(String.self, forKey: .meaning),
            value: DecodingError.require(stated.whole, or: .dataCorruptedError(forKey: .value, in: row, debugDescription: "\(stated.text) is not an integer")))
    }
}

extension RecordParameter: Decodable {
    private enum Key: String, CodingKey {
        case path, title, meaning, subject, kind, unit, code, scalar, seed, least, most, cases, flags
        case usualLeast = "usual_least"
        case usualMost = "usual_most"
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let row = try decoder.container(keyedBy: Key.self)
        func endpoint(_ key: Key, default missing: Double) throws(any Error) -> (value: Double, whole: Int128?) {
            let stated = try row.decodeIfPresent(JSONValue.self, forKey: key) ?? .number(missing)
            let value = try DecodingError.require(
                stated.stated.flatMap { value in value.isNaN ? nil : value }, or: .dataCorruptedError(forKey: key, in: row, debugDescription: "\(stated.text) is not a limit"))
            return (value, stated.whole)
        }
        func range<Number: Comparable>(_ low: Number, _ high: Number, at key: Key) throws(any Error) -> ClosedRange<Number> {
            try DecodingError.require(low <= high, .dataCorruptedError(forKey: key, in: row, debugDescription: "The limits \(low) and \(high) are out of order"))
            return low...high
        }
        let low = try endpoint(.least, default: -.infinity)
        let high = try endpoint(.most, default: .infinity)
        let scalar = try row.decodeIfPresent(String.self, forKey: .scalar).flatMap { RecordLayout.Field.listed[$0]?.scalar }
        let whole =
            switch scalar {
            case .integer(let bounds)?: bounds != 0...1
            default: false
            }
        let cases = try row.decode(forKey: .cases, default: [Case]())
        let mask = try row.decode(forKey: .flags, default: false) ? cases.mask : nil
        func bounds() throws(any Error) -> ClosedRange<Int128>? {
            switch (whole, mask) {
            case (false, nil): return nil
            default: break
            }
            let first = low.whole ?? Int128(exactly: low.value.rounded(.up)) ?? (low.value < 0 ? .min : .max)
            let last = high.whole ?? Int128(exactly: high.value.rounded(.down)) ?? (high.value < 0 ? .min : .max)
            switch mask {
            case nil: return try range(first, last, at: .most)
            case let mask?:
                let allowed = try range(max(first, 0), min(last, mask), at: .most)
                func below(_ limit: Int128) -> Int128 {
                    let width = Int128.bitWidth - (limit & ~mask).leadingZeroBitCount
                    return width == 0 ? limit : mask & (limit | ((1 << (width - 1)) - 1))
                }
                return try range(mask - below(mask - allowed.lowerBound), below(allowed.upperBound), at: .most)
            }
        }
        let integers = try bounds()
        let hard =
            switch (mask, integers) {
            case (.some, let bounds?): Double(bounds.lowerBound)...Double(bounds.upperBound)
            default: try range(low.value, high.value, at: .most)
            }
        let usual = try range(endpoint(.usualLeast, default: hard.lowerBound).value, endpoint(.usualMost, default: hard.upperBound).value, at: .usualMost)
        let code = try row.decode(forKey: .unit, default: parameter_unit.one.rawValue)
        let unit = try DecodingError.require(parameter_unit(rawValue: code), or: .dataCorruptedError(forKey: .unit, in: row, debugDescription: "Unknown parameter unit \(code)"))
        try self.init(
            name: row.decode(forKey: .path), title: row.decode(forKey: .title), meaning: row.decode(forKey: .meaning, default: ""), subject: row.decodeIfPresent(String.self, forKey: .subject),
            kind: row.decode(forKey: .kind), unit: unit, code: row.decode(forKey: .code, default: "1"), isWhole: whole, isSeed: row.contains(.seed), limits: hard, usual: usual, cases: cases,
            mask: mask, integerLimits: integers)
    }
}

extension RecordParameter {

    // --- [UNITS]

    public var displayUnit: Dimension? {
        switch unit {
        case .meter: usual.upperBound < 1 ? UnitLength.millimeters : UnitLength.meters
        case .radian: UnitAngle.degrees
        case .kelvin: UnitTemperature.celsius
        default: unit.dimension
        }
    }

    public var symbol: String { displayUnit?.symbol ?? (code == "1" ? "" : code) }
    package var shownStep: Double? { isWhole ? abs(shown(1) - shown(0)) : nil }

    public func shown(_ number: Double) -> Double { displayUnit.flatMap { unit in number.isFinite ? measurement(number)?.converted(to: unit).value : nil } ?? number }
    public func shown(_ range: ClosedRange<Double>) -> ClosedRange<Double> { shown(range.lowerBound)...shown(range.upperBound) }
    public func stored(_ number: Double) -> Double { displayUnit.flatMap { unit in self.number(Measurement(value: number, unit: unit)) } ?? number }
    public func measurement(_ number: Double) -> Measurement<Dimension>? { unit.dimension.map { dimension in Measurement(value: number, unit: dimension) } }
    public func number<Unit: Dimension>(_ measurement: Measurement<Unit>) -> Double? { (unit.dimension as? Unit).map { dimension in measurement.converted(to: dimension).value } }

    // --- [LIMITS]

    public func refusal(of number: Double) -> RenderingError.Refusal? { refusal(of: .number(number), at: name) }

    func refusal(of value: JSONValue, at place: String, row: Int? = nil) -> RenderingError.Refusal? {
        let number = value.double ?? .nan
        return switch (number.isNaN, value.whole, mask) {
        case (true, _, _): .init(.invalid, at: place, row: row, stating: "\(title) is not a number")
        case (_, nil, _) where isWhole || isCombined: .init(.invalid, at: place, row: row, value: number, stating: "\(title) is \(number), and takes a whole number")
        case (_, let word?, let mask?) where word & ~mask != 0: .init(.unknown, at: place, row: row, value: Double(exactly: word), stating: "\(title) has unknown bits in \(word)")
        case (_, let word?, _) where integerLimits?.contains(word) == true: nil
        case _ where integerLimits == nil && limits.contains(number): nil
        default: .init(value, outside: limits, at: place, titled: title, row: row, integers: integerLimits)
        }
    }
}
