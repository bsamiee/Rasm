public import Foundation
public import OrderedCollections
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ListedRecord: Ranged where Frame == Void {
    static var listing: String { get }
    static var layout: RecordLayout { get }
}

public struct RecordParameter: Equatable, Sendable {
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
    public let limits: ClosedRange<Double>
    public let usual: ClosedRange<Double>
    public let cases: [Case]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecordParameter: Decodable {
    private enum Key: String, CodingKey {
        case path, title, meaning, subject, kind, unit, scalar, least, most, cases
        case usualLeast = "usual_least"
        case usualMost = "usual_most"
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let row = try decoder.container(keyedBy: Key.self)
        let isSingle = try row.decodeIfPresent(String.self, forKey: .scalar) == "float32"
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

extension RecordParameter {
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
