internal import Concurrency
package import CoreFoundation
internal import Dispatch
internal import Encoding
package import IOKit
package import Processes

// --- [TYPES] ---------------------------------------------------------------------------

package struct RegistryEntry: Equatable, Sendable {
    private final class Object: Sendable {
        let name: io_object_t

        init?(taking name: io_object_t) {
            switch name {
            case IO_OBJECT_NULL: return nil
            default: self.name = name
            }
        }

        deinit { _ = IOObjectRelease(name) }

        static func acquire<Failure: Error>(or failure: (kern_return_t?) -> Failure, _ open: (inout io_object_t) -> kern_return_t) throws(Failure) -> Object {
            var name: io_object_t = IO_OBJECT_NULL
            let status = open(&name)
            let object = Object(taking: name)
            try Failure.require(status == KERN_SUCCESS, failure(status))
            return try Failure.require(object, or: failure(nil))
        }

        static func acquire(for query: HostQuery, _ open: (inout io_object_t) -> kern_return_t) throws(HostError) -> Object {
            try acquire(or: { status in status.map { HostError.mach(query, MachStatus($0)) } ?? .absent(query) }, open)
        }

        static func next(in iterator: io_iterator_t, for query: HostQuery) throws(HostError) -> io_object_t {
            let name = IOIteratorNext(iterator)
            try HostError.require(name != IO_OBJECT_NULL || IOIteratorIsValid(iterator) != 0, .superseded(query))
            return name
        }
    }

    private let object: Object

    package init?(taking name: io_registry_entry_t) {
        switch Object(taking: name) {
        case let object?: self.object = object
        case nil: return nil
        }
    }

    package init?(retaining name: io_registry_entry_t) { self.init(taking: name != IO_OBJECT_NULL && IOObjectRetain(name) == KERN_SUCCESS ? name : IO_OBJECT_NULL) }

    package init?(matching query: CFMutableDictionary) { self.init(taking: IOServiceGetMatchingService(kIOMainPortDefault, query)) }

    package init?(matching id: UInt64, conformingTo className: String? = nil) {
        let query: CFMutableDictionary? = IORegistryEntryIDMatching(id)
        switch query.flatMap({ Self(matching: $0) }) {
        case let entry? where entry.id == id && className.map(entry.conforms(to:)) != false: self = entry
        default: return nil
        }
    }

    package init?(matching service: String) throws(HostError) {
        let query = HostQuery.registry(service)
        let matching = try unsafe query.require(IOServiceMatching(service))
        let iterator = try Object.acquire(for: query) { iterator in unsafe IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) }
        defer { extendLifetime(iterator) }
        try self.init(taking: Object.next(in: iterator.name, for: query))
    }

    package init?(path: String) { self.init(taking: IORegistryEntryCopyFromPath(kIOMainPortDefault, path as CFString)) }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.withObject { left in rhs.withObject { right in IOObjectIsEqualTo(left, right) != 0 } } }

    package func withObject<Value, Failure: Error>(_ use: (io_registry_entry_t) throws(Failure) -> Value) throws(Failure) -> Value {
        defer { extendLifetime(object) }
        return try use(object.name)
    }

    package var identity: Result<UInt64, MachStatus> {
        withObject { name in
            var id: UInt64 = 0
            let status = unsafe IORegistryEntryGetRegistryEntryID(name, &id)
            return switch status {
            case KERN_SUCCESS where id != 0: .success(id)
            case KERN_SUCCESS: .failure(MachStatus(KERN_FAILURE))
            default: .failure(MachStatus(status))
            }
        }
    }

    package var id: UInt64? { identity.success }
    package var isAttached: Bool { isInPlane(kIOServicePlane) }
    package func isInPlane(_ plane: String) -> Bool { withObject { name in unsafe IORegistryEntryInPlane(name, plane) != 0 } }
    package var className: String? { withObject { name in unsafe IOObjectCopyClass(name)?.takeRetainedValue() as String? } }

    package func conforms(to className: String) -> Bool { withObject { name in unsafe IOObjectConformsTo(name, className) != 0 } }

    package static func integer<Value: FixedWidthInteger>(_ value: Any?) -> Value? { value.flatMap { value in decodedProperty(value, allowingFloatingPointIntegers: false) } }

    package static func flag(_ value: Any?) -> Bool? { value.flatMap { value in decodedProperty(value, as: Bool.self) ?? integer(value).flatMap { (word: UInt8) in word < 2 ? word == 1 : nil } } }

    package subscript(key: String, plane plane: String = kIOServicePlane, options options: IOOptionBits = 0) -> Any? {
        withObject { name in unsafe IORegistryEntrySearchCFProperty(name, plane, key as CFString, kCFAllocatorDefault, options) }
    }

    package func setProperties(_ values: CFDictionary) -> kern_return_t { withObject { IORegistryEntrySetCFProperties($0, values) } }

    package func properties<Failure: Error>(or failure: (kern_return_t) -> Failure) throws(Failure) -> CFDictionary {
        defer { extendLifetime(object) }
        var copied: Unmanaged<CFMutableDictionary>?
        let status = unsafe IORegistryEntryCreateCFProperties(object.name, &copied, kCFAllocatorDefault, 0)
        let properties = unsafe copied?.takeRetainedValue()
        try Failure.require(status == KERN_SUCCESS, failure(status))
        return try Failure.require(properties, or: failure(KERN_FAILURE))
    }

    func properties(for query: HostQuery) throws(HostError) -> [String: Any] { try query.decode(properties(or: { HostError.mach(query, MachStatus($0)) })) }

    package func entries<Value, Failure: Error>(
        _ options: IOOptionBits, in plane: String = kIOServicePlane, or failure: (kern_return_t) -> Failure, _ read: (Self) throws(Failure) -> Value
    ) throws(Failure) -> [Value] {
        let iterator = try withObject { name throws(Failure) in
            try Object.acquire(or: { failure($0 ?? KERN_FAILURE) }) { cursor in unsafe IORegistryEntryCreateIterator(name, plane, options, &cursor) }
        }
        defer { extendLifetime(iterator) }
        let entries = sequence(state: iterator.name) { cursor in Self(taking: IOIteratorNext(cursor)) }
        let values = try entries.map(read)
        try Failure.require(IOIteratorIsValid(iterator.name) != 0, failure(kIOReturnNotReady))
        return values
    }

    package func nearest<Value>(in plane: String = kIOServicePlane, stoppingAt boundary: @escaping (Self) -> Bool = { _ in false }, _ read: @escaping (Self) -> Value?) -> Value? {
        Self.nearest(
            to: self, by: \.id,
            parents: { entry in
                do throws(MachStatus) {
                    return try boundary(entry) ? [] : entry.entries(IOOptionBits(kIORegistryIterateParents), in: plane, or: MachStatus.init) { entry throws(MachStatus) in entry }
                } catch { return [] }
            }, read)
    }

    static func nearest<Node, Value>(to root: Node, by id: @escaping (Node) -> UInt64?, parents: @escaping (Node) -> [Node], _ read: @escaping (Node) -> Value?) -> Value? {
        var visited = Set([id(root)].compactMap(\.self))
        let levels = sequence(first: [root]) { level in
            let next = level.flatMap(parents).filter { node in id(node).map { visited.insert($0).inserted } == true }
            return next.isEmpty ? nil : next
        }
        return levels.joined().lazy.compactMap(read).first { _ in true }
    }

    package func parents<Value, Failure: Error>(
        from path: Set<UInt64> = [], in plane: String = kIOServicePlane, or failure: Failure, until boundary: (Self, UInt64) -> Value?, merging combine: ([Value]) -> Value
    ) throws(Failure) -> Value {
        let owners = try entries(
            IOOptionBits(kIORegistryIterateParents), in: plane, or: { _ in failure },
            { parent throws(Failure) -> Value in
                let id = try Failure.require(parent.id, or: failure)
                try Failure.require(!path.contains(id), failure)
                switch boundary(parent, id) {
                case let owner?: return owner
                case nil: return try parent.parents(from: path.union([id]), in: plane, or: failure, until: boundary, merging: combine)
                }
            })
        return combine(owners)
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
            case (.observing(let port), .services(let iterator)):
                do throws(HostError) { try port.invalidate(iterator) } catch { state = .failed(error) }
                signal.yield()
            case (.observing, .properties): signal.yield()
            case (.opening, _), (.failed, _), (.finished, _): return
            }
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

    package static func changes<Value: Equatable & Sendable>(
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
