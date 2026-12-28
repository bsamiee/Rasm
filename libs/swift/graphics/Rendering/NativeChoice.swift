internal import Containers
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeChoice: RawRepresentable, Codable, Sendable where RawValue: FixedWidthInteger { static var listing: String { get } }

private let known = Mutex(BoundedCache<ObjectIdentifier, [RecordParameter.Case]>())

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NativeChoice {
    public static var cases: [RecordParameter.Case] { known.value(forKey: ObjectIdentifier(Self.self)) { RecordParameter.Case.listed(listing, by: Self.self) } }

    public var name: String? { Self.cases.first { choice in choice.value == Int64(rawValue) }?.name }

    public static func read(from decoder: any Decoder) throws(any Error) -> Self { try Self(stated: JSONValue(from: decoder)) }

    public func write(to encoder: any Encoder) throws(any Error) { try stated.encode(to: encoder) }

    public var codingKey: any CodingKey { StringCodingKey(stringValue: name ?? "\(rawValue)") }

    public init?(codingKey key: some CodingKey) {
        func plain(_ name: String) -> String { name.filter { letter in letter != "_" }.lowercased() }
        let number = Self.cases.first { choice in plain(choice.name) == plain(key.stringValue) }?.value
        switch number.flatMap({ number in RawValue(exactly: number) }).flatMap({ raw in Self(rawValue: raw) }) {
        case let choice?: self = choice
        case nil: return nil
        }
    }

    internal var stated: JSONValue { Self.cases.stated(Int64(rawValue)) }

    internal init(stated: JSONValue) throws(RenderingError) {
        switch Self.cases.number(stated).flatMap({ number in RawValue(exactly: number) }).flatMap({ raw in Self(rawValue: raw) }) {
        case let choice?: self = choice
        case nil: throw .refused(.init(.unknown, at: String(describing: Self.self), stating: "\(stated.text) is no \(String(describing: Self.self)), which is one of \(Self.cases.map(\.name).joined(separator: ", "))"))
        }
    }
}

extension RecordParameter.Case {
    internal static func listed(_ listing: String, by choice: Any.Type) -> [Self] {
        switch Result(catching: { () throws(any Error) in try JSONDecoder().decode([Self].self, from: Data(listing.utf8)) }) {
        case .success(let cases): cases
        case .failure(let error): preconditionFailure("The cases of \(choice) cannot be read: \(error)")
        }
    }
}

extension [RecordParameter.Case] {
    internal func stated(_ number: Int64) -> JSONValue {
        let parts = filter { part in part.value > 0 && part.value & number == part.value }
        let isSum = !parts.isEmpty && parts.reduce(0) { sum, part in sum | part.value } == number
        return switch first(where: { choice in choice.value == number }) {
        case let choice?: .string(choice.name)
        case nil: isSum ? .array(parts.map { part in .string(part.name) }) : .integer(Int128(number))
        }
    }

    internal func number(_ stated: JSONValue) -> Int64? {
        switch stated {
        case .string(let name): return first { choice in choice.name == name }?.value
        case .integer(let number): return first { choice in choice.value == number }?.value
        case .array(let parts):
            let numbers = parts.compactMap(number)
            return numbers.count == parts.count ? numbers.reduce(0) { sum, part in sum | part } : nil
        case .null, .bool, .unsignedInteger, .number, .object: return nil
        }
    }
}
