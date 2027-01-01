internal import Encoding
internal import Foundation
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
    public static let languageServer = Self(framing: .contentLength, cancel: "$/cancelRequest", failures: .errorObjects(cancelled: .requestCancelled), allowsBatches: false, rules: .languageServer)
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
    private var controls: (cancel: UTF8Key?, acknowledge: UTF8Key?, idKey: UTF8Key) { (cancel.map(UTF8Key.init), acknowledge.map(UTF8Key.init), UTF8Key(idKey)) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.controls == rhs.controls && (lhs.framing, lhs.failures, lhs.version, lhs.allowsBatches, lhs.rules) == (rhs.framing, rhs.failures, rhs.version, rhs.allowsBatches, rhs.rules)
    }

    func control(_ method: String, in fields: KeyedDecodingContainer<Envelope.Key>) throws(any Error) -> Envelope.Member? {
        func matches(_ name: String?) -> Bool { name?.utf8.elementsEqual(method.utf8) == true }
        do {
            return switch rules {
            case _ where matches(cancel): try .interrupt(target(in: fields))
            case _ where matches(acknowledge): try .acknowledge(target(in: fields))
            case .effect where matches("@effect/rpc/Ping"): .ping
            case .effect where matches("@effect/rpc/Pong"): .pong
            case .effect where matches("@effect/rpc/Eof"): .eof
            default: nil
            }
        } catch let error as DecodingError { return .malformedControl(error) }
    }

    private func target(in fields: KeyedDecodingContainer<Envelope.Key>) throws(any Error) -> Envelope.ID {
        let params = try fields.nestedContainer(keyedBy: StringCodingKey.self, forKey: .params)
        let key = StringCodingKey(stringValue: idKey)
        try DecodingError.require(
            params.allKeys.contains { $0.stringValue.utf8.elementsEqual(idKey.utf8) }, .keyNotFound(key, .init(codingPath: params.codingPath, debugDescription: "Missing control target")))
        let id = try params.decode(Envelope.ID.self, forKey: key)
        try DecodingError.require(rules.allows(id), .dataCorruptedError(forKey: key, in: params, debugDescription: "Invalid control target"))
        return id
    }
}

extension Dialect.Rules {
    func allows(_ id: Envelope.ID) -> Bool {
        switch (self, id.value) {
        case (_, .string): true
        case (.languageServer, let value): value.whole(as: Int32.self) != nil
        case (.modelContext, let value): value.whole(as: Int128.self) != nil || value.whole(as: UInt128.self) != nil
        case (_, .integer), (_, .unsignedInteger), (_, .null): true
        case (_, .number(let value)): value.isFinite && value.rounded(.towardZero) != value
        case (_, .decimal(let value)): value.isFinite && value.exponent < 0
        case (_, .array), (_, .object), (_, .bool): false
        }
    }

    func requireArguments(in fields: KeyedDecodingContainer<Envelope.Key>) throws(any Error) {
        let structured = self != .effect && fields.contains(.params) ? fields : nil
        do { _ = try structured?.nestedContainer(keyedBy: StringCodingKey.self, forKey: .params) } catch DecodingError.typeMismatch where self != .modelContext {
            _ = try fields.nestedUnkeyedContainer(forKey: .params)
        }
    }
}
