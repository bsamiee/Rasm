internal import Concurrency
internal import Encoding
internal import Foundation
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class SubmissionWaits: Sendable {
    struct Lookup: Hashable, Sendable {
        private let source: (any AnyObject & Sendable)?
        private let type: ObjectIdentifier
        private let key: any Hashable & Sendable

        init<Key: Hashable & Sendable, Value>(_ key: Key, from source: (any AnyObject & Sendable)? = nil, as _: Value.Type) {
            (self.source, type, self.key) = (source, ObjectIdentifier((Key, Value).self), key)
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.source === rhs.source && lhs.type == rhs.type && AnyHashable(lhs.key) == AnyHashable(rhs.key) }

        func hash(into hasher: inout Hasher) {
            hasher.combine(source.map(ObjectIdentifier.init))
            hasher.combine(type)
            hasher.combine(AnyHashable(key))
        }
    }

    private struct State {
        var found: [Lookup: any Sendable] = [:]
        var waits: [Lookup: (refusal: RenderingError?, find: @Sendable () async throws(RenderingError) -> any Sendable)] = [:]
    }

    @TaskLocal package static var current: SubmissionWaits?
    @TaskLocal private static var producer: Lookup?
    private static let dependencies = Mutex<[Lookup: [ObjectIdentifier: Set<Lookup>]]>([:])

    let showsEarlier: Bool
    let pictureOperation = UUID()
    private let state = Mutex(State())

    package init(showsEarlier: Bool = false) { self.showsEarlier = showsEarlier }

    package var isEmpty: Bool { state.withLock(\.waits.isEmpty) }

    // --- [LOOKUPS]

    func found<Value: Sendable>(_ lookup: @autoclosure () -> Lookup, as _: Value.Type) -> Value? { state.withLock { held in held.found.isEmpty ? nil : held.found[lookup()] as? Value } }

    package func value<Value: Sendable>(for key: some Hashable & Sendable, _ find: @escaping @Sendable () async throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try value(Lookup(key, as: Value.self), requiring: .requiredInput, find)
    }

    func value<Value: Sendable>(
        _ lookup: Lookup, requiring requirement: RenderingError.Requirement, _ find: @escaping @Sendable () async throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value { try RenderingError.require(ready(lookup, requiring: requirement, find), or: .unmet(requirement)) }

    func ready<Value: Sendable>(_ lookup: Lookup, requiring requirement: RenderingError.Requirement?, _ find: @escaping @Sendable () async throws(RenderingError) -> Value) -> Value? {
        state.withLock { held in
            let found = held.found[lookup] as? Value
            let refusal = requirement.map(RenderingError.unmet) ?? held.waits[lookup]?.refusal
            held.waits[lookup] = found == nil ? (refusal, { () async throws(RenderingError) in try await find() }) : nil
            return found
        }
    }

    // --- [ATTEMPTS]

    package func blocks(_ error: RenderingError) -> Bool { state.withLock { held in held.waits.values.contains { wait in wait.refusal == error } } }

    package func collecting<Value>(on renderer: Renderer? = nil, _ body: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try Renderer.$active.withValue(renderer ?? Renderer.active) { Self.$current.withValue(self) { Result { () throws(RenderingError) in try body() } } }.get()
    }

    package func arrive() async throws(RenderingError) {
        let waits = state.withLock { held in exchange(&held.waits, with: [:]) }
        let id = ObjectIdentifier(self)
        try Self.producer.map { producer throws(RenderingError) in
            let waiting = Set(waits.keys)
            try Self.dependencies.withLock { held throws(RenderingError) in
                let reachable = sequence(state: (pending: waiting, seen: Set<Lookup>())) { [dependencies = held] state -> Lookup? in
                    state.pending.popFirst().map { lookup in
                        state.seen.insert(lookup)
                        dependencies[lookup]?.values.forEach { children in state.pending.formUnion(children.subtracting(state.seen)) }
                        return lookup
                    }
                }
                try RenderingError.require(!reachable.contains(producer), .circular, at: String(describing: Self.self), stating: "This work waits for its own result")
                held[producer, default: [:]][id] = waiting
            }
        }
        defer {
            Self.producer.map { producer in
                Self.dependencies.withLock { held in
                    held[producer]?[id] = nil
                    held[producer] = held[producer]?.isEmpty == true ? nil : held[producer]
                }
            }
        }
        let found = try await waits.concurrentMap { lookup, wait async throws(RenderingError) in (lookup, try await Self.producing(lookup, wait.find).get()) }
        state.withLock { held in held.found.merge(found) { _, latest in latest } }
    }

    static func producing<Value>(_ lookup: Lookup, _ body: () async throws(RenderingError) -> Value) async -> Result<Value, RenderingError> {
        await $current.withValue(nil) { await $producer.withValue(lookup) { await Result(catching: body) } }
    }

    package static func retrying<Value>(_ body: (SubmissionWaits) async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        let waits = SubmissionWaits()
        func attempt() async -> Result<Value, RenderingError> {
            await Result { () async throws(RenderingError) in
                try RenderingError.checkCancellation()
                return try await body(waits)
            }
        }
        func retry(_ outcome: Result<Value, RenderingError>) async throws(RenderingError) -> Result<Value, RenderingError>? {
            switch outcome {
            case .failure(let error) where waits.blocks(error):
                try await waits.arrive()
                return await attempt()
            case .success, .failure: return nil
            }
        }
        var outcome = await attempt()
        while let next = try await retry(outcome) { outcome = next }
        return try outcome.get()
    }
}
