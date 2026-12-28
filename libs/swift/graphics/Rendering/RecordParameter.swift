public import Foundation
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

public struct RecordParameter: Equatable, ListedParameter {
    public enum Kind: String, Decodable, Sendable { case number, color, choice, part, picture, guide, response, rows, entry, surface, word, field }

    public struct Case: Decodable, Equatable, Sendable {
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

extension RecordParameter: Decodable {
    private enum Key: String, CodingKey {
        case path, title, meaning, subject, kind, unit, code, scalar, seed, least, most, cases
        case usualLeast = "usual_least"
        case usualMost = "usual_most"
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let row = try decoder.container(keyedBy: Key.self)
        let scalar = try row.decodeIfPresent(String.self, forKey: .scalar)
        let isSingle = scalar == "float32"
        (code, isWhole, isSeed) = try (row.decodeIfPresent(String.self, forKey: .code) ?? "1", scalar?.contains("int") == true, row.contains(.seed))
        func number(_ key: Key) throws(any Error) -> Double? { try row.decodeIfPresent(Double.self, forKey: key).map { number in isSingle ? Double(Float(number).description) ?? number : number } }
        (name, title, kind) = try (row.decode(String.self, forKey: .path), row.decode(String.self, forKey: .title), row.decode(Kind.self, forKey: .kind))
        (meaning, subject) = try (row.decodeIfPresent(String.self, forKey: .meaning) ?? "", row.decodeIfPresent(String.self, forKey: .subject))
        unit = try parameter_unit(rawValue: row.decodeIfPresent(UInt32.self, forKey: .unit) ?? parameter_unit_one.rawValue)
        limits = try (number(.least) ?? -.infinity)...(number(.most) ?? .infinity)
        usual = try (number(.usualLeast) ?? limits.lowerBound)...(number(.usualMost) ?? limits.upperBound)
        cases = try row.decodeIfPresent([Case].self, forKey: .cases) ?? []
    }

    internal static func listed(by record: any ListedRecord.Type) -> [String: Self] {
        switch Result(catching: { () throws(any Error) in try JSONDecoder().decode([Self].self, from: Data(record.listing.utf8)) }) {
        case .success(let parameters): Dictionary(uniqueKeysWithValues: parameters.map { parameter in (parameter.name, parameter) })
        case .failure(let error): preconditionFailure("The listing of \(record) cannot be read: \(error)")
        }
    }
}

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
    public static var parameters: OrderedDictionary<String, RecordParameter> {
        OrderedDictionary(RecordLayout(of: Self.self).fields.compactMap { field in field.parameter.map { parameter in (field.name, parameter) } }) { first, _ in first }
    }

    public static func parameter(_ member: KeyPath<Self, some FieldNumber>) -> RecordParameter? {
        let place = MemoryLayout<Self>.place(of: member)
        return RecordLayout(of: Self.self).fields.first { field in field.offset == place }?.parameter
    }

    public static func refusals(of number: some BinaryFloatingPoint, at member: KeyPath<Self, some FieldNumber>) -> [RenderingError.Refusal] {
        [parameter(member)].compactMap(\.self).compactMap { parameter in parameter.refusal(of: Double(number), at: "\(String(describing: Self.self)).\(parameter.name)") }
    }

    public static var layout: RecordLayout { RecordLayout(of: Self.self) }

    public func refusals(in _: Void) -> [RenderingError.Refusal] {
        var record = self
        return Self.layout.hold(&record)
    }

    public var held: Self {
        var record = self
        _ = RecordLayout(of: Self.self).hold(&record)
        return record
    }
}
