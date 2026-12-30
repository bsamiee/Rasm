internal import Containers
package import Encoding
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let known = Mutex(BoundedCache<ObjectIdentifier, [RecordParameter.Case]>())

// --- [TYPES] ---------------------------------------------------------------------------

public protocol NativeChoice: RawRepresentable, Codable, Sendable where RawValue: FixedWidthInteger { static var listing: String { get } }

extension NativeChoice {
    public static var cases: [RecordParameter.Case] { known.value(forKey: ObjectIdentifier(Self.self)) { [RecordParameter.Case](listing: listing, of: Self.self) } }

    private var listed: RecordParameter.Case? { Self.cases.first { choice in choice.value == Int64(rawValue) } }

    public var name: String? { listed?.name }

    package var meaning: String? { listed?.meaning }

    public static func read(from decoder: any Decoder) throws(any Error) -> Self { try Self(stated: JSONValue(from: decoder)) }

    public func write(to encoder: any Encoder) throws(any Error) { try stated.encode(to: encoder) }

    public var codingKey: any CodingKey { StringCodingKey(stringValue: name ?? "\(rawValue)") }

    public init?(codingKey key: some CodingKey) {
        func plain(_ name: String) -> String { name.filter { letter in letter != "_" }.lowercased() }
        let name = plain(key.stringValue)
        self.init(Self.cases.first { choice in plain(choice.name) == name }?.value)
    }

    private init?(_ number: Int64?) {
        switch number.flatMap({ number in RawValue(exactly: number) }).flatMap({ raw in Self(rawValue: raw) }) {
        case let choice?: self = choice
        case nil: return nil
        }
    }

    package var stated: JSONValue { Self.cases.stated(Int64(rawValue)) }

    init(stated: JSONValue) throws(RenderingError) {
        switch Self(Self.cases.number(stated)) {
        case let choice?: self = choice
        case nil:
            throw .refused(
                .init(.unknown, at: String(describing: Self.self), stating: "\(stated.text) is no \(String(describing: Self.self)), which is one of \(Self.cases.map(\.name).joined(separator: ", "))"))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [RecordParameter.Case] {
    func stated(_ number: Int64) -> JSONValue {
        switch first(where: { choice in choice.value == number }) {
        case let choice?: return .string(choice.name)
        case nil:
            let parts = filter { part in part.value > 0 && part.value & number == part.value }
            let isSum = !parts.isEmpty && parts.reduce(0) { sum, part in sum | part.value } == number
            return isSum ? .array(parts.map { part in .string(part.name) }) : .integer(Int128(number))
        }
    }

    func number(_ stated: JSONValue) -> Int64? {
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
