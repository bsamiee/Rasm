private import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

package final class CallbackRegistry<Handler: Sendable>: Sendable {
    // --- [STATE]

    private let entries = Mutex<(next: UInt, live: [UInt: (handler: Handler, release: @Sendable (Registration) -> Void)])>((1, [:]))

    package init() {}

    package subscript(context: UnsafeRawPointer?) -> Handler? { entries.withLock { entries in entries.live[unsafe UInt(bitPattern: context)]?.handler } }

    // --- [OPERATIONS]

    package func register(_ handler: Handler, releasing release: @escaping @Sendable (Registration) -> Void = { _ in }) -> Registration {
        Registration(
            registry: self,
            token: entries.withLock { entries in
                let token = entries.next
                (entries.next, entries.live[token]) = (token &+ 1, (handler, release))
                return token
            })
    }

    // --- [REGISTRATION]

    package final class Registration: Sendable {
        private let registry: CallbackRegistry
        private let token: UInt

        package var context: UnsafeMutableRawPointer? { unsafe UnsafeMutableRawPointer(bitPattern: token) }

        fileprivate init(registry: CallbackRegistry, token: UInt) { (self.registry, self.token) = (registry, token) }

        deinit { cancel() }

        package func cancel() { _ = registry.entries.withLock { entries in entries.live.removeValue(forKey: token) }.map { entry in entry.release(self) } }
    }
}
