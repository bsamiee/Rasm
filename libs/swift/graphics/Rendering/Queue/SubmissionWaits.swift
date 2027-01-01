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

        fileprivate func depend(on waiting: Set<Self>, during id: UUID) throws(RenderingError) {
            try SubmissionWaits.dependencies.withLock { held throws(RenderingError) in
                let reachable = sequence(state: (pending: waiting, seen: Set<Self>())) { [dependencies = held] state -> Self? in
                    state.pending.popFirst().map { lookup in
                        state.seen.insert(lookup)
                        dependencies[lookup]?.values.forEach { children in state.pending.formUnion(children.subtracting(state.seen)) }
                        return lookup
                    }
                }
                try RenderingError.require(!reachable.contains(self), .circular, at: String(describing: SubmissionWaits.self), stating: "This work waits for its own result")
                held[self, default: [:]][id] = waiting
            }
        }

        fileprivate func finished(_ id: UUID) {
            extendLifetime(
                SubmissionWaits.dependencies.withLock { held in
                    let retired = held[self]?.removeValue(forKey: id)
                    held[self] = held[self]?.isEmpty == true ? nil : held[self]
                    return retired
                })
        }
    }

    private struct Request: Sendable {
        let find: @Sendable () async throws(RenderingError) -> any Sendable
        var requirements: [RenderingError.Requirement] = []

        mutating func require(_ requirement: RenderingError.Requirement?) {
            switch requirement {
            case let requirement? where !requirements.contains(requirement): requirements.append(requirement)
            default: break
            }
        }
    }

    private struct State {
        var found: [Lookup: any Sendable] = [:]
        var waits: [Lookup: Request] = [:]

        func value<Value: Sendable>(for lookup: Lookup, as _: Value.Type) -> Value? { found[lookup].flatMap { stored in stored as? Value } }
    }

    @TaskLocal package static var current: SubmissionWaits?
    @TaskLocal private static var producer: Lookup?
    private static let dependencies = Mutex<[Lookup: [UUID: Set<Lookup>]]>([:])

    let showsEarlier: Bool
    let pictureOperation = UUID()
    private let state = Mutex(State())

    package init(showsEarlier: Bool = false) { self.showsEarlier = showsEarlier }

    package var isEmpty: Bool { state.withLock(\.waits.isEmpty) }

    // --- [LOOKUPS] ---------------------------------------------------------------------

    func found<Value: Sendable>(_ lookup: @autoclosure () -> Lookup, as type: Value.Type) -> Value? { state.withLock { held in held.found.isEmpty ? nil : held.value(for: lookup(), as: type) } }

    package func value<Value: Sendable>(for key: some Hashable & Sendable, _ find: @escaping @Sendable () async throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try value(Lookup(key, as: Value.self), requiring: .requiredInput, find)
    }

    func value<Value: Sendable>(
        _ lookup: Lookup, requiring requirement: RenderingError.Requirement, _ find: @escaping @Sendable () async throws(RenderingError) -> Value
    ) throws(RenderingError) -> Value { try RenderingError.require(ready(lookup, requiring: requirement, find), or: .unmet(requirement)) }

    func ready<Value: Sendable>(_ lookup: Lookup, requiring requirement: RenderingError.Requirement?, _ find: @escaping @Sendable () async throws(RenderingError) -> Value) -> Value? {
        state.withLock { held in
            switch held.value(for: lookup, as: Value.self) {
            case let value?: return value
            case nil:
                held.waits[lookup, default: Request(find: { () async throws(RenderingError) in try await find() })].require(requirement)
                return nil
            }
        }
    }

    // --- [ATTEMPTS] --------------------------------------------------------------------

    package func blocks(_ error: RenderingError) -> Bool {
        switch error {
        case .unmet(let requirement): state.withLock { held in held.waits.values.contains { wait in wait.requirements.contains(requirement) } }
        default: false
        }
    }

    package func collecting<Value>(on renderer: Renderer? = nil, _ body: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try Renderer.$active.withValue(renderer ?? Renderer.active) { Self.$current.withValue(self) { Result { () throws(RenderingError) in try body() } } }.get()
    }

    package func arrive() async throws(RenderingError) { _ = try await arrive(blocking: false) }

    private func arrive(blocking: Bool) async throws(RenderingError) -> Bool {
        let pending = state.withLock { held in exchange(&held.waits, with: [:]) }
        try RenderingError.checkCancellation()
        let waits = blocking ? pending.filter { !$0.value.requirements.isEmpty } : pending
        lazy var id = UUID()
        try Self.producer?.depend(on: Set(waits.keys), during: id)
        defer { Self.producer?.finished(id) }
        let found = try await waits.concurrentMap { lookup, wait async throws(RenderingError) in (lookup, try await Self.producing(lookup, wait.find).get()) }
        defer { extendLifetime(found) }
        try RenderingError.checkCancellation()
        return state.withLock { held in
            let count = held.found.count
            held.found.merge(found) { prior, _ in prior }
            return held.found.count > count
        }
    }

    static func producing<Value>(_ lookup: Lookup, _ body: () async throws(RenderingError) -> Value) async -> Result<Value, RenderingError> {
        await $current.withValue(nil) { await $producer.withValue(lookup) { await Result(catching: body) } }
    }

    package static func retrying<Value>(_ body: (SubmissionWaits) async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        let waits = SubmissionWaits()
        defer { extendLifetime(waits.state.withLock { held in exchange(&held.waits, with: [:]) }) }
        try RenderingError.checkCancellation()
        func attempt() async -> Result<Value, RenderingError> { await Result { () async throws(RenderingError) in try await body(waits) } }
        var outcome = await attempt()
        while case .failure(let error) = outcome, waits.blocks(error), try await waits.arrive(blocking: true) { outcome = await attempt() }
        return try outcome.get()
    }
}
