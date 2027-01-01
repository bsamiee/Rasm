private import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let lastCallbackToken = Atomic<UInt>(0)

// --- [TYPES] ---------------------------------------------------------------------------

public final class CallbackRegistry<Handler: Sendable>: Sendable {
    public final class Registration: Sendable {
        private let registry: CallbackRegistry
        private let token: UInt

        fileprivate init(_ registry: CallbackRegistry, token: UInt) { (self.registry, self.token) = (registry, token) }

        deinit { cancel() }

        public var context: UnsafeMutableRawPointer? { unsafe UnsafeMutableRawPointer(bitPattern: token) }

        public func cancel() { extendLifetime(registry.revoke(token)) }

        public func retire() async { _ = await registry.revoke(token)?.drained?.wait() }
    }

    private struct Entry: Sendable {
        let handler: Handler
        var claims = 0
        var drained: Deferred<Void, Never>?

        var available: Handler? { drained == nil ? handler : nil }

        mutating func claim() -> Handler? {
            available.map { handler in
                claims += 1
                return handler
            }
        }
    }

    private let entries = Mutex<[UInt: Entry]>([:])

    public init() {}

    public subscript(context: UnsafeRawPointer?) -> Handler? { entries.withLock { $0[UInt(bitPattern: context)]?.available } }

    public func register(_ handler: Handler) -> Registration {
        let token = lastCallbackToken.add(1, ordering: .relaxed).newValue
        entries.withLock { $0[token] = Entry(handler: handler) }
        return Registration(self, token: token)
    }

    public func withHandler<Value: ~Copyable, Failure: Error>(for context: UnsafeRawPointer?, _ body: (Handler) throws(Failure) -> Value) throws(Failure) -> Value? {
        let token = UInt(bitPattern: context)
        return try entries.withLock { $0[token]?.claim() }.map { handler throws(Failure) in
            defer { finish(token) }
            return try body(handler)
        }
    }

    private func revoke(_ token: UInt) -> Entry? {
        entries.withLock { held in
            held.index(forKey: token).map { index in
                switch held.values[index].claims {
                case 0: return held.remove(at: index).value
                default:
                    held.values[index].drained = held.values[index].drained ?? Deferred()
                    return held.values[index]
                }
            }
        }
    }

    private func finish(_ token: UInt) {
        let retired = entries.withLock { held -> Entry? in
            held.index(forKey: token).flatMap { index in
                held.values[index].claims -= 1
                return held.values[index].claims == 0 && held.values[index].drained != nil ? held.remove(at: index).value : nil
            }
        }
        retired?.drained?.resolve()
    }
}
