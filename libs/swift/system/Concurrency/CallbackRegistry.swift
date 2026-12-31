private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class CallbackRegistry<Handler: Sendable>: Sendable {
    package final class Registration: Sendable {
        private let registry: CallbackRegistry
        private let token: UInt

        fileprivate init(_ registry: CallbackRegistry, token: UInt) { (self.registry, self.token) = (registry, token) }

        deinit { cancel() }

        package var context: UnsafeMutableRawPointer? { unsafe UnsafeMutableRawPointer(bitPattern: token) }

        package func cancel() { _ = registry.handlers.withLock { handlers in handlers.entries.removeValue(forKey: token) } }
    }

    private let handlers = Mutex(Registrations<Handler>())

    package init() {}

    package subscript(context: UnsafeRawPointer?) -> Handler? { handlers.withLock { handlers in handlers.entries[UInt(bitPattern: context)] } }

    package func register(_ handler: Handler) -> Registration { Registration(self, token: handlers.withLock { handlers in handlers.add(handler) }) }
}
