internal import Containers
package import Encoding
internal import Foundation
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let known = Mutex(BoundedCache<ObjectIdentifier, [RecordParameter.Case]>())

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeChoice: RawRepresentable, Codable, Sendable where RawValue: FixedWidthInteger { static var listing: String { get } }

extension NativeChoice {
    public init?(codingKey key: some CodingKey) {
        func plain(_ name: String) -> String { name.filter { letter in letter != "_" }.lowercased() }
        let name = plain(key.stringValue)
        self.init(Self.cases.first { choice in plain(choice.name) == name }?.value)
    }

    init(stated: JSONValue, at place: String) throws(RenderingError) {
        let word = try Self.cases.number(stated, isCombined: Self.isCombined, at: place) { number in RawValue(exactly: number) != nil }
        self = try RenderingError.require(Self(word), or: .refused(.init(.unknown, at: place, stating: "\(stated.text) is no \(Self.self)")))
    }

    private init?(_ number: Int128?) {
        switch number.flatMap({ number in RawValue(exactly: number) }).flatMap({ raw in Self(rawValue: raw) }) {
        case let choice?: self = choice
        case nil: return nil
        }
    }

    public static var cases: [RecordParameter.Case] {
        known.value(forKey: ObjectIdentifier(Self.self)) {
            switch Result(catching: { () throws(any Error) in try JSONDecoder().decode([RecordParameter.Case].self, from: Data(listing.utf8)) }) {
            case .success(let cases): cases
            case .failure(let error): preconditionFailure("The listing of \(Self.self) cannot be read: \(error)")
            }
        }
    }

    private static var isCombined: Bool { Self.self is any OptionSet.Type }
    private var listed: RecordParameter.Case? { Self.cases.first { choice in choice.value == rawValue } }
    public var name: String? { listed?.name }
    package var meaning: String? { listed?.meaning }
    public var codingKey: any CodingKey { StringCodingKey(stringValue: name ?? "\(rawValue)") }
    package var stated: JSONValue { Int128(exactly: rawValue).map { Self.cases.stated($0, isCombined: Self.isCombined) } ?? .unsignedInteger(UInt128(rawValue)) }

    public static func read(from decoder: any Decoder) throws(any Error) -> Self { try Self(stated: JSONValue(from: decoder), at: DesignParts.path(for: decoder.codingPath)) }
    public func write(to encoder: any Encoder) throws(any Error) { try stated.encode(to: encoder) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [RecordParameter.Case] {
    package var mask: Int128 { reduce(0) { bits, choice in bits | choice.value } }

    package func names(for number: Int128, isCombined: Bool) -> [String]? {
        switch first(where: { choice in choice.value == number }) {
        case let exact?: return [exact.name]
        case nil where isCombined:
            let parts = filter { choice in choice.value != 0 && choice.value & number == choice.value }
            return parts.mask == number ? parts.map(\.name) : nil
        case nil: return nil
        }
    }

    func stated(_ number: Int128, isCombined: Bool) -> JSONValue {
        switch names(for: number, isCombined: isCombined) {
        case let names? where names.count == 1: .string(names[0])
        case let names?: .array(names.map(JSONValue.string))
        case nil: .integer(number)
        }
    }

    func number(_ stated: JSONValue, isCombined: Bool, at place: String, fitting fits: (Int128) -> Bool) throws(RenderingError) -> Int128 {
        let mask = isCombined ? self.mask : 0
        func contribution(_ part: JSONValue, at path: String) throws(RenderingError) -> Int128 {
            let word: Int128? =
                switch part {
                case .string(let name): first { choice in choice.name == name }?.value
                case .integer, .unsignedInteger, .number, .decimal:
                    part.whole(as: Int128.self).flatMap { number in (isCombined ? number & ~mask == 0 : contains { choice in choice.value == number }) ? number : nil }
                default: nil
                }
            return try RenderingError.require(
                word.flatMap { number in fits(number) ? number : nil }, or: .refused(.init(.unknown, at: path, stating: "\(part.text) is no choice of \(map(\.name).joined(separator: ", "))")))
        }
        return switch stated {
        case .array(let parts) where isCombined:
            try parts.enumerated().folded(from: Int128.zero) { word, entry throws(RenderingError) in try word | contribution(entry.element, at: "\(place)[\(entry.offset)]") }
        default: try contribution(stated, at: place)
        }
    }
}
