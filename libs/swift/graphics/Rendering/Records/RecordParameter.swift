internal import Encoding
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import ParametersLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ListedRecord: Ranged where Frame == Void { static var storage: RecordStorage<Self> { get } }

@MemberwiseInit(.package) public struct RecordParameter: Equatable, Sendable {
    public enum Kind: String, Decodable, Sendable { case number, color, choice, part, picture, guide, response, rows, entry, surface, word, field }

    @MemberwiseInit(.package) public struct Case: Decodable, Equatable, Sendable {
        public let name: String
        public let title: String
        public let meaning: String?
        public let value: Int64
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
    @Init(default: false) public let isCombined: Bool
}

// --- [LISTINGS]

extension RecordParameter: Decodable {
    private enum Key: String, CodingKey {
        case path, title, meaning, subject, kind, unit, code, scalar, seed, least, most, cases, flags
        case usualLeast = "usual_least"
        case usualMost = "usual_most"
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let row = try decoder.container(keyedBy: Key.self)
        func limits(_ least: Key, _ most: Key, within outer: ClosedRange<Double>) throws(any Error) -> ClosedRange<Double> {
            let ends = try [(least, outer.lowerBound), (most, outer.upperBound)].map { key, missing throws(any Error) in try row.decodeIfPresent(JSONValue.self, forKey: key)?.stated ?? missing }
            return switch (ends[0], ends[1]) {
            case (let low, let high) where low <= high: low...high
            default: throw DecodingError.dataCorruptedError(forKey: most, in: row, debugDescription: "The limits \(ends[0]) and \(ends[1]) are out of order")
            }
        }
        let hard = try limits(.least, .most, within: -.infinity ... .infinity)
        let scalar: String = try row.decode(forKey: .scalar, default: "")
        try self.init(
            name: row.decode(forKey: .path), title: row.decode(forKey: .title), meaning: row.decode(forKey: .meaning, default: ""), subject: row.decodeIfPresent(String.self, forKey: .subject),
            kind: row.decode(forKey: .kind), unit: parameter_unit(rawValue: row.decode(forKey: .unit, default: parameter_unit_one.rawValue)), code: row.decode(forKey: .code, default: "1"),
            isWhole: scalar.hasPrefix("int") || scalar.hasPrefix("uint"), isSeed: row.contains(.seed), limits: hard, usual: limits(.usualLeast, .usualMost, within: hard),
            cases: row.decode(forKey: .cases, default: []), isCombined: row.decode(forKey: .flags, default: false))
    }
}

// --- [UNITS]

extension RecordParameter {
    public var displayUnit: Dimension? {
        switch unit {
        case parameter_unit_meter: usual.upperBound < 1 ? UnitLength.millimeters : UnitLength.meters
        case parameter_unit_radian: UnitAngle.degrees
        case parameter_unit_kelvin: UnitTemperature.celsius
        default: unit.dimension
        }
    }

    public var symbol: String { displayUnit?.symbol ?? (code == "1" ? "" : code) }

    public func shown(_ number: Double) -> Double { displayUnit.flatMap { unit in number.isFinite ? measurement(number)?.converted(to: unit).value : nil } ?? number }

    public func shown(_ range: ClosedRange<Double>) -> ClosedRange<Double> { shown(range.lowerBound)...shown(range.upperBound) }

    public func stored(_ number: Double) -> Double { displayUnit.flatMap { unit in self.number(Measurement(value: number, unit: unit)) } ?? number }

    public func measurement(_ number: Double) -> Measurement<Dimension>? { unit.dimension.map { dimension in Measurement(value: number, unit: dimension) } }

    public func number<Unit: Dimension>(_ measurement: Measurement<Unit>) -> Double? { (unit.dimension as? Unit).map { dimension in measurement.converted(to: dimension).value } }

    // --- [LIMITS]

    public func refusal(of number: Double) -> RenderingError.Refusal? { refusal(of: .number(number), at: name) }

    func refusal(of value: JSONValue, at place: String) -> RenderingError.Refusal? {
        let number = value.double ?? .nan
        return switch (number.isNaN, isWhole && value.whole == nil, limits.contains(number)) {
        case (true, _, _): .init(.invalid, at: place, stating: "\(title) is not a number")
        case (_, true, _): .init(.invalid, at: place, value: number, stating: "\(title) is \(number), and takes a whole number")
        case (_, _, true): nil
        default: .init(value, outside: limits, at: place, titled: title)
        }
    }
}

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
        let lanes = RecordLayout(measuring: Value.self).isRecord ? [] : layout.lanes(at: member)
        return Set(lanes.map { lane in lane.parameter?.name }).count == 1 ? lanes.first : nil
    }
}
