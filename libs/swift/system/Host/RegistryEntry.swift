internal import Concurrency
internal import CoreFoundation
internal import Dispatch
internal import Encoding
internal import IOKit

// --- [TYPES] ---------------------------------------------------------------------------

struct RegistryEntry: Sendable {
    private final class Object: Sendable {
        let name: io_object_t

        init?(taking name: io_object_t) {
            switch name {
            case IO_OBJECT_NULL: return nil
            default: self.name = name
            }
        }

        deinit { _ = IOObjectRelease(name) }

        static func acquire(for query: HostQuery, _ open: (inout io_object_t) -> kern_return_t) throws(HostError) -> Object {
            var name: io_object_t = IO_OBJECT_NULL
            let status = open(&name)
            let object = Object(taking: name)
            try query.check(status)
            return try query.require(object)
        }

        static func next(in iterator: io_iterator_t, for query: HostQuery) throws(HostError) -> io_object_t {
            let name = IOIteratorNext(iterator)
            try HostError.require(name != IO_OBJECT_NULL || IOIteratorIsValid(iterator) != 0, .superseded(query))
            return name
        }
    }

    private let object: Object

    private init?(taking name: io_registry_entry_t) {
        switch Object(taking: name) {
        case let object?: self.object = object
        case nil: return nil
        }
    }

    init?(matching service: String) throws(HostError) {
        let query = HostQuery.registry(service)
        let matching = try unsafe query.require(IOServiceMatching(service))
        let iterator = try Object.acquire(for: query) { iterator in unsafe IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) }
        defer { extendLifetime(iterator) }
        try self.init(taking: Object.next(in: iterator.name, for: query))
    }

    init?(path: String) { self.init(taking: IORegistryEntryCopyFromPath(kIOMainPortDefault, path as CFString)) }

    subscript(key: String) -> Any? {
        defer { extendLifetime(object) }
        return unsafe IORegistryEntryCreateCFProperty(object.name, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    func properties(for query: HostQuery) throws(HostError) -> [String: Any] {
        defer { extendLifetime(object) }
        var copied: Unmanaged<CFMutableDictionary>?
        let status = unsafe IORegistryEntryCreateCFProperties(object.name, &copied, kCFAllocatorDefault, 0)
        let properties = unsafe copied?.takeRetainedValue()
        try query.check(status)
        return try query.decode(properties)
    }
}

// --- [OBSERVATION] ---------------------------------------------------------------------

extension RegistryEntry {
    private actor Observation {
        private enum Event: Sendable {
            case services(io_iterator_t)
            case properties
        }

        private enum State {
            case opening
            case observing(Port)
            case failed(HostError)
            case finished
        }

        private static let callbacks = CallbackRegistry<@Sendable (Event) -> Void>()

        @safe private final class Port {
            private let service: String
            private let pointer: IONotificationPortRef
            private let callback: CallbackRegistry<@Sendable (Event) -> Void>.Registration
            private var notifications: [Object] = []
            private var attachment: (entry: RegistryEntry, interest: Object)?

            init(matching service: String, on queue: DispatchSerialQueue, _ receive: @escaping @Sendable (Event) -> Void) throws(HostError) {
                self.service = service
                let query = HostQuery.registry(service)
                unsafe pointer = try query.require(IONotificationPortCreate(kIOMainPortDefault))
                callback = Observation.callbacks.register(receive)
                notifications = try [kIOTerminatedNotification, kIOFirstMatchNotification].map { kind throws(HostError) in
                    let matching = try unsafe query.require(IOServiceMatching(service))
                    let iterator = try Object.acquire(for: query) { token in
                        unsafe IOServiceAddMatchingNotification(pointer, kind, matching, { context, iterator in unsafe Observation.callbacks[context]?(.services(iterator)) }, callback.context, &token)
                    }
                    try invalidate(iterator.name)
                    return iterator
                }
                unsafe IONotificationPortSetDispatchQueue(pointer, queue)
            }

            deinit {
                callback.cancel()
                attachment = nil
                notifications.removeAll()
                unsafe IONotificationPortDestroy(pointer)
            }

            func invalidate(_ iterator: io_iterator_t) throws(HostError) {
                let query = HostQuery.registry(service)
                while case let object = try Object.next(in: iterator, for: query), object != IO_OBJECT_NULL { try query.check(IOObjectRelease(object)) }
                attachment = nil
            }

            func current() throws(HostError) -> RegistryEntry? {
                switch attachment {
                case let attachment?: return attachment.entry
                case nil:
                    attachment = try RegistryEntry(matching: service).map { entry throws(HostError) in
                        let interest = try Object.acquire(for: .registry(service)) { token in
                            unsafe IOServiceAddInterestNotification(
                                pointer, entry.object.name, kIOGeneralInterest, { context, _, _, _ in unsafe Observation.callbacks[context]?(.properties) }, callback.context, &token)
                        }
                        return (entry, interest)
                    }
                    return attachment?.entry
                }
            }
        }

        private let service: String
        private let signal: AsyncStream<Void>.Continuation
        private nonisolated let queue: DispatchSerialQueue
        private var state = State.opening

        init(_ service: String, posting signal: AsyncStream<Void>.Continuation) {
            self.service = service
            self.signal = signal
            queue = DispatchSerialQueue(label: service, qos: .utility)
        }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        isolated deinit { state = .finished }

        nonisolated func cancel() { queue.async { [self] in assumeIsolated { $0.state = .finished } } }

        private func receive(_ event: Event) {
            switch (state, event) {
            case (.observing(let port), .services(let iterator)): do throws(HostError) { try port.invalidate(iterator) } catch { state = .failed(error) }
            case (.observing, .properties): break
            case (.opening, _), (.failed, _), (.finished, _): return
            }
            signal.yield()
        }

        func sample<Value: Sendable>(_ read: @Sendable (RegistryEntry?) throws(HostError) -> Value) -> Result<Value, HostError>? {
            do throws(HostError) {
                try HostError.checkCancellation()
                let port: Port
                switch state {
                case .finished: return nil
                case .failed(let error): throw error
                case .observing(let active): port = active
                case .opening:
                    let opened = try Port(matching: service, on: queue) { [weak self] event in self?.assumeIsolated { $0.receive(event) } }
                    state = .observing(opened)
                    port = opened
                }
                let result = Result { () throws(HostError) in try read(port.current()) }
                try HostError.checkCancellation()
                return result
            } catch {
                state = .finished
                signal.finish()
                return .failure(error)
            }
        }
    }

    static func changes<Value: Equatable & Sendable>(
        matching service: String, _ read: @escaping @Sendable (RegistryEntry?) throws(HostError) -> Value
    ) -> some AsyncSequence<Result<Value, HostError>, Never> & Sendable {
        PerIterator(iterator: {
            let (events, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let observation = Observation(service, posting: signal)
            signal.onTermination = { [weak observation] _ in observation?.cancel() }
            return events.compactReadings({ await observation.sample(read) }, removingDuplicates: { previous, next in previous.failure == nil && previous == next }).makeAsyncIterator()
        })
    }
}
