internal import Encoding
public import Foundation
internal import MemberwiseInit
public import OrderedCollections
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ListedRecord: Ranged where Frame == Void {
    static var listing: String { get }
    static var layout: RecordLayout { get }
}

public protocol ListedParameter: Sendable {
    var name: String { get }
    var title: String { get }
    var meaning: String { get }
    var unit: parameter_unit { get }
    var code: String { get }
    var limits: ClosedRange<Double> { get }
    var usual: ClosedRange<Double> { get }
    var isWhole: Bool { get }
    var isSeed: Bool { get }
}

@MemberwiseInit(.package) public struct RecordParameter: Equatable, ListedParameter {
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTINGS]

extension RecordParameter: Decodable {
    private enum Key: CodingKey { case path, title, meaning, subject, kind, unit, code, scalar, seed, least, most, usualLeast, usualMost, cases }

    public init(from decoder: any Decoder) throws(any Error) {
        let row = try decoder.container(keyedBy: Key.self)
        func number(_ key: Key, else other: Double) throws(any Error) -> Double { try row.decode(forKey: key, default: other) }
        let limits = try number(.least, else: -.infinity)...number(.most, else: .infinity)
        let unit: UInt32 = try row.decode(forKey: .unit, default: parameter_unit_one.rawValue)
        let scalar: String = try row.decode(forKey: .scalar, default: "")
        try self.init(
            name: row.decode(forKey: .path), title: row.decode(forKey: .title), meaning: row.decode(forKey: .meaning, default: ""), subject: row.decodeIfPresent(String.self, forKey: .subject),
            kind: row.decode(forKey: .kind), unit: parameter_unit(rawValue: unit), code: row.decode(forKey: .code, default: "1"), isWhole: scalar.contains("int"), isSeed: row.contains(.seed), limits: limits,
            usual: number(.usualLeast, else: limits.lowerBound)...number(.usualMost, else: limits.upperBound), cases: row.decode(forKey: .cases, default: []))
    }

    internal static func listed(by record: any ListedRecord.Type) -> [String: Self] {
        Dictionary(uniqueKeysWithValues: [Self](listing: record.listing, of: record).map { parameter in (parameter.name, parameter) })
    }
}

extension Array where Element: Decodable {
    internal init(listing text: String, of type: Any.Type) {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        switch Result(catching: { () throws(any Error) in try decoder.decode(Self.self, from: Data(text.utf8)) }) {
        case .success(let rows): self = rows
        case .failure(let error): preconditionFailure("The listing of \(type) cannot be read: \(error)")
        }
    }
}

// --- [UNITS]

extension ListedParameter {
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

    public func refusal(of number: Double) -> RenderingError.Refusal? { refusal(of: number, at: name) }

    internal func refusal(of number: Double, at place: String) -> RenderingError.Refusal? {
        switch (number.isNaN, limits.contains(number)) {
        case (true, _): .init(.invalid, at: place, stating: "\(title) is not a number")
        case (false, true): nil
        case (false, false): .init(number, outside: limits, at: place, titled: title)
        }
    }
}

extension ListedRecord where Self: BitwiseCopyable {
    public static var layout: RecordLayout { RecordLayout(of: Self.self) }

    public static var parameters: OrderedDictionary<String, RecordParameter> {
        OrderedDictionary(layout.fields.compactMap { field in field.parameter.map { parameter in (field.name, parameter) } }) { first, _ in first }
    }

    public static func parameter(_ member: KeyPath<Self, some FieldNumber>) -> RecordParameter? {
        let place = MemoryLayout<Self>.place(of: member)
        return layout.lanes(in: place..<(place + 1)).first?.parameter
    }

    public static func refusals(of number: some BinaryFloatingPoint, at member: KeyPath<Self, some FieldNumber>) -> [RenderingError.Refusal] {
        [parameter(member).flatMap { parameter in parameter.refusal(of: Double(number), at: "\(String(describing: Self.self)).\(parameter.name)") }].compactMap(\.self)
    }

    private var answered: (held: Self, refusals: [RenderingError.Refusal]) {
        var record = self
        let refusals = RecordLayout(of: Self.self).hold(&record)
        return (record, refusals)
    }

    public var held: Self { answered.held }

    public func refusals(in _: Void) -> [RenderingError.Refusal] { answered.refusals }
}
