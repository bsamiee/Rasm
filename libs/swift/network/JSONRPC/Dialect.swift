internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Dialect: Equatable, Sendable {
    public enum Framing: Sendable {
        case lines
        case contentLength
    }

    public enum Failures: Equatable, Sendable {
        case causes
        case errorObjects(cancelled: JSONRPCError.ErrorObject.Code?)
    }

    public enum Version: String, Codable, Sendable { case two = "2.0" }

    public enum Rules: Sendable { case standard, effect, languageServer, modelContext }

    public static let standard = Self()
    public static let effect = Self(cancel: "@effect/rpc/Interrupt", acknowledge: "@effect/rpc/Ack", idKey: "requestId", failures: .causes, rules: .effect)
    public static let languageServer = Self(
        framing: .contentLength, cancel: "$/cancelRequest", failures: .errorObjects(cancelled: .requestCancelled), allowsBatches: false, rules: .languageServer)
    public static let modelContext = Self(cancel: "notifications/cancelled", idKey: "requestId", allowsBatches: false, rules: .modelContext)

    public var framing: Framing = .lines
    public var cancel: String? = nil
    public var acknowledge: String? = nil
    public var idKey: String = "id"
    public var failures: Failures = .errorObjects(cancelled: nil)
    public var version: Version? = .two
    public var allowsBatches: Bool = true
    public var rules: Rules = .standard

    var uncorrelated: Envelope.ID? { rules == .modelContext ? nil : .null }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        [lhs.cancel, lhs.acknowledge, lhs.idKey].map { $0.map(UTF8Key.init) } == [rhs.cancel, rhs.acknowledge, rhs.idKey].map { $0.map(UTF8Key.init) }
            && (lhs.framing, lhs.failures, lhs.version, lhs.allowsBatches, lhs.rules) == (rhs.framing, rhs.failures, rhs.version, rhs.allowsBatches, rhs.rules)
    }

    func control(_ method: String, in fields: KeyedDecodingContainer<Envelope.Key>) throws(any Error) -> Envelope.Member? {
        do {
            return switch UTF8Key(method) {
            case let name where name == cancel.map(UTF8Key.init): try .interrupt(target(in: fields))
            case let name where name == acknowledge.map(UTF8Key.init): try .acknowledge(target(in: fields))
            case UTF8Key("@effect/rpc/Ping") where rules == .effect: .ping
            case UTF8Key("@effect/rpc/Pong") where rules == .effect: .pong
            case UTF8Key("@effect/rpc/Eof") where rules == .effect: .eof
            default: nil
            }
        } catch let error as DecodingError { return .malformedControl(error) }
    }

    private func target(in fields: KeyedDecodingContainer<Envelope.Key>) throws(any Error) -> Envelope.ID {
        let params = try fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: .params)
        let id = try params.allKeys.first { UTF8Key($0.stringValue) == UTF8Key(idKey) }.map { try params.decode(Envelope.ID.self, forKey: $0) }
        return try DecodingError.require(
            id.flatMap { rules.allows($0) ? $0 : nil }, or: .dataCorrupted(.init(codingPath: params.codingPath, debugDescription: "Invalid control target \(idKey)")))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dialect.Rules {
    func allows(_ id: Envelope.ID) -> Bool {
        switch (self, id.value) {
        case (_, .array), (_, .object), (_, .bool): false
        case (_, .string): true
        case (.languageServer, .integer(let value)): Int32(exactly: value) != nil
        case (.languageServer, _): false
        case (_, .integer), (_, .unsignedInteger): true
        case (.modelContext, _): false
        case (_, .null): true
        case (_, .number(let value)): value.rounded(.towardZero) != value
        }
    }

    func requireArguments(in fields: KeyedDecodingContainer<Envelope.Key>) throws(any Error) {
        let structured = self != .effect && fields.contains(.params) ? fields : nil
        do { _ = try structured?.nestedContainer(keyedBy: StringCodingKey.self, forKey: .params) }
        catch DecodingError.typeMismatch where self != .modelContext { _ = try fields.nestedUnkeyedContainer(forKey: .params) }
    }
}
