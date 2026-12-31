internal import AsyncAlgorithms
internal import Concurrency
internal import Encoding
internal import Foundation
internal import JSONRPC
internal import TestSupport
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

struct Stall: Sendable {
    let taken = Deferred<Void, Never>()
    private let released = Deferred<Void, Never>()

    func release() { released.resolve() }

    fileprivate func hold() async throws {
        try await (taken.resolve() ? released : nil)?.value()
    }
}

struct LineTransport: Sendable {
    let lines: AsyncThrowingStream<Data, any Error>
    let input: AsyncThrowingStream<Data, any Error>.Continuation
    let written: AsyncStream<Data>
    private let output: AsyncStream<Data>.Continuation

    init() { ((lines, input), (written, output)) = (AsyncThrowingStream<Data, any Error>.makeStream(), AsyncStream<Data>.makeStream()) }

    func write(_ message: Data) throws(POSIXError) {
        switch output.yield(message) {
        case .enqueued: ()
        case .dropped, .terminated: throw POSIXError(.EPIPE)
        @unknown default: throw POSIXError(.EPIPE)
        }
    }

    func finishWriting() { output.finish() }

    func transport(stalling stall: Stall? = nil) -> Transport {
        .messages(lines) { message in
            try write(message)
            try await stall?.hold()
        }
    }

    func push(_ line: String) { input.yield(Data(line.utf8)) }

    func reply() async throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: try #require(await written.first { _ in true }, "Expected a message")) }

    static func serving<Request: Decodable & Sendable>(
        dialect: Dialect = .effect, configuration: Server.Configuration = .init(), clock: any Clock<Duration> = SuspendingClock(), stalling stall: Stall? = nil,
        dropping drops: AsyncStream<JSONRPCError>.Continuation? = nil, _ perform: @escaping @Sendable (Request) async throws -> Server.Response, _ exercise: (Self) async throws -> Void
    ) async throws -> Result<[JSONValue], JSONRPCError> {
        let wire = Self()
        let server = Server(on: wire.transport(stalling: stall), dialect: dialect, configuration: configuration, clock: clock, onDrop: { failure in drops?.yield(failure) }, perform)
        async let running = Result { () async throws(JSONRPCError) in
            defer { wire.finishWriting() }
            try await server.run()
        }
        let exercised = await Result { try await exercise(wire) }
        stall?.release()
        wire.input.finish()
        let ended = await running
        try exercised.get()
        let replies = try await Array(wire.written.map { try JSONDecoder().decode(JSONValue.self, from: $0) })
        return ended.map { replies }
    }
}

struct Peer: Sendable {
    let incoming: AsyncThrowingStream<Data, any Error>.Continuation
    let outgoing: AsyncStream<Data>

    static func connect<Value: Sendable>(
        dialect: Dialect = .effect, options: Connection<JSONRPCError>.Options = .init(timeout: .seconds(5)), stalling stall: Stall? = nil,
        _ body: (Connection<JSONRPCError>, Self) async throws -> Value
    ) async throws -> Value {
        let wire = LineTransport()
        defer { wire.finishWriting() }
        let connection = Connection(to: wire.transport(stalling: stall), dialect: dialect, options: options)
        async let running: Void = connection.run()
        let outcome = await Result { try await body(connection, Self(incoming: wire.input, outgoing: wire.written)) }
        stall?.release()
        connection.close()
        try await running
        return try outcome.get()
    }

    func sent() async throws -> [String: JSONValue] {
        let line = try #require(await outgoing.first { _ in true }, "Expected a message from the connection")
        return try JSONDecoder().decode([String: JSONValue].self, from: line)
    }

    func sentID() async throws -> JSONValue { try #require(try await sent()["id"]) }

    func nextID() async throws -> String { String(decoding: try JSONEncoder().encode(try await sentID()), as: UTF8.self) }

    func reply(_ fields: [String: JSONValue]) throws { incoming.yield(try JSONEncoder().encode(fields.merging(["jsonrpc": .string("2.0")]) { field, _ in field })) }

    func chunk(_ values: Int128..., to id: JSONValue) throws { try reply(["id": id, "chunk": .bool(true), "result": .array(values.map(JSONValue.integer))]) }

    func push(_ line: String) { incoming.yield(Data(line.utf8)) }
}

func answer(_ id: Int, _ result: JSONValue) -> JSONValue { .object(["jsonrpc": .string("2.0"), "id": .integer(Int128(id)), "result": result]) }

func control(_ method: String, _ id: JSONValue?) -> [String: JSONValue] {
    ["jsonrpc": .string("2.0"), "method": .string("@effect/rpc/\(method)"), "params": .object(["requestId": id ?? .null])]
}

func canonical(_ value: JSONValue) throws -> String {
    String(decoding: try JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(value), as: UTF8.self)
}

extension HeldClock {
    static func passing(_ durations: [Duration]) -> HeldClock { HeldClock { duration in try await (durations.contains(duration) ? nil : Deferred<Void, Never>())?.value() } }

    static func expiring(_ limit: Duration, once event: Deferred<Void, Never>) -> HeldClock { HeldClock { duration in try await (duration == limit ? event : Deferred()).value() } }
}
