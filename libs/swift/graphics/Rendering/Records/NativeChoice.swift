internal import Containers
package import Encoding
internal import Foundation
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let known = Mutex(BoundedCache<ObjectIdentifier, [RecordParameter.Case]>())

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeChoice: RawRepresentable, Codable, Sendable where RawValue: FixedWidthInteger { static var listing: String { get } }

extension NativeChoice {
    public static var cases: [RecordParameter.Case] {
        known.value(forKey: ObjectIdentifier(Self.self)) {
            switch Result(catching: { () throws(any Error) in try JSONDecoder().decode([RecordParameter.Case].self, from: Data(listing.utf8)) }) {
            case .success(let cases): cases
            case .failure(let error): preconditionFailure("The listing of \(Self.self) cannot be read: \(error)")
            }
        }
    }

    private static var isCombined: Bool { Self.self is any OptionSet.Type }

    private var listed: RecordParameter.Case? { Self.cases.first { choice in choice.value == Int64(exactly: rawValue) } }

    public var name: String? { listed?.name }

    package var meaning: String? { listed?.meaning }

    public static func read(from decoder: any Decoder) throws(any Error) -> Self { try Self(stated: JSONValue(from: decoder)) }

    public func write(to encoder: any Encoder) throws(any Error) { try stated.encode(to: encoder) }

    public var codingKey: any CodingKey { StringCodingKey(stringValue: name ?? "\(rawValue)") }

    public init?(codingKey key: some CodingKey) {
        func plain(_ name: String) -> String { name.filter { letter in letter != "_" }.lowercased() }
        let name = plain(key.stringValue)
        self.init(Self.cases.first { choice in plain(choice.name) == name }.map { choice in Int128(choice.value) })
    }

    private init?(_ number: Int128?) {
        switch number.flatMap({ number in RawValue(exactly: number) }).flatMap({ raw in Self(rawValue: raw) }) {
        case let choice?: self = choice
        case nil: return nil
        }
    }

    package var stated: JSONValue { Self.cases.stated(Int128(rawValue), isCombined: Self.isCombined) }

    init(stated: JSONValue) throws(RenderingError) {
        let names = Self.cases.map(\.name).joined(separator: ", ")
        self = try RenderingError.require(
            Self(Self.cases.number(stated, isCombined: Self.isCombined)),
            or: .refused(.init(.unknown, at: String(describing: Self.self), stating: "\(stated.text) is no \(Self.self), which is one of \(names)")))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [RecordParameter.Case] {
    func stated(_ number: Int128, isCombined: Bool) -> JSONValue {
        let parts = filter { part in isCombined && part.value != 0 && Int128(part.value) & number == Int128(part.value) }
        let isSum = isCombined && parts.reduce(Int128.zero) { sum, part in sum | Int128(part.value) } == number
        return first { choice in Int128(choice.value) == number }.map { choice in .string(choice.name) } ?? (isSum ? .array(parts.map { part in .string(part.name) }) : .integer(number))
    }

    func number(_ stated: JSONValue, isCombined: Bool) -> Int128? {
        switch stated {
        case .string(let name): return first { choice in choice.name == name }.map { choice in Int128(choice.value) }
        case .integer, .unsignedInteger, .number:
            let mask = reduce(Int128.zero) { mask, choice in mask | Int128(choice.value) }
            return stated.whole.flatMap { number in contains { choice in Int128(choice.value) == number } || isCombined && number & ~mask == 0 ? number : nil }
        case .array(let parts) where isCombined:
            let numbers = parts.compactMap { part in number(part, isCombined: false) }
            return numbers.count == parts.count ? numbers.reduce(0) { sum, part in sum | part } : nil
        case .null, .bool, .array, .object: return nil
        }
    }
}
