private import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct RemoteMethod<Params: Sendable, Output: Sendable>: Hashable, Sendable, ExpressibleByStringLiteral {
    private let key: UTF8Key

    public init(_ name: String) { key = UTF8Key(name) }
    public init(stringLiteral name: String) { self.init(name) }

    public var name: String { borrow { key.text } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RemoteMethod {
    public func call(_ params: Params, over transport: Transport, dialect: Dialect = .effect, options: Connection<JSONRPCError>.Options = .init()) async throws(JSONRPCError) -> Output
    where Params: Encodable, Output: Decodable {
        try await Connection(to: transport, dialect: dialect, options: options).run { client async throws(JSONRPCError) in try await client.request(self, params) }
    }

    public func serve<Failure: Error>(
        on transport: Transport, dialect: Dialect = .effect, configuration: Server.Configuration = .init(), clock: any Clock<Duration> = SuspendingClock(),
        onReady: @escaping @Sendable () -> Void = {}, onDrop: @escaping @Sendable (JSONRPCError) -> Void = { _ in }, _ perform: @escaping @Sendable (Params) async throws(Failure) -> Output
    ) async throws(JSONRPCError) where Params: Decodable, Output: Encodable {
        let server = Server(on: transport, dialect: dialect, configuration: configuration, clock: clock, userInfo: [:], onReady: onReady, onDrop: onDrop) { method, envelope in
            try JSONRPCError.require(Self(method) == self, .methodNotFound(method))
            let params = try envelope.fields.decode(Params.self, forKey: .params)
            return Incoming { try await .value(perform(params)) }
        }
        try await server.run()
    }
}
