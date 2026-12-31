internal import Concurrency
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

package final class SubmissionWaits: Sendable {
    struct Lookup: Hashable, Sendable {
        private let source: ObjectIdentifier?
        private let type: ObjectIdentifier
        private let key: any Hashable & Sendable

        init<Value>(_ key: some Hashable & Sendable, from source: AnyObject? = nil, as _: Value.Type) {
            (self.source, type, self.key) = (source.map(ObjectIdentifier.init), ObjectIdentifier(Value.self), key)
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.source == rhs.source && lhs.type == rhs.type && AnyHashable(lhs.key) == AnyHashable(rhs.key) }

        func hash(into hasher: inout Hasher) {
            hasher.combine(source)
            hasher.combine(type)
            hasher.combine(AnyHashable(key))
        }
    }

    private struct Wait: Sendable {
        let refusal: RenderingError?
        let find: @Sendable () async throws(RenderingError) -> any Sendable
    }

    private struct State {
        var found: [Lookup: any Sendable] = [:]
        var waits: [Lookup: Wait] = [:]
    }

    @TaskLocal package static var current: SubmissionWaits?
    @TaskLocal private static var producer: Lookup?
    private static let dependencies = Mutex<[Lookup: Set<Lookup>]>([:])

    let showsEarlier: Bool
    let pictures = FieldImages()
    private let state = Mutex(State())

    package init(showsEarlier: Bool = false) { self.showsEarlier = showsEarlier }

    package var isEmpty: Bool { state.withLock(\.waits.isEmpty) }

    // --- [LOOKUPS]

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
            held.waits[lookup] = found == nil ? Wait(refusal: refusal) { () async throws(RenderingError) in try await find() } : nil
            return found
        }
    }

    // --- [ATTEMPTS]

    package func blocks(_ error: RenderingError) -> Bool { state.withLock { held in held.waits.values.contains { wait in wait.refusal == error } } }

    package func collecting<Value>(_ body: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        try Self.$current.withValue(self) { Result { () throws(RenderingError) in try body() } }.get()
    }

    package func arrive() async throws(RenderingError) {
        let waits = state.withLock { held in exchange(&held.waits, with: [:]) }
        let producer = Self.producer
        try Self.dependencies.withLock { held throws(RenderingError) in
            let isCircular = producer.map { producer in Self.reaches(producer, from: Set(waits.keys), in: held) } ?? false
            try RenderingError.require(!isCircular, .circular, at: String(describing: Self.self), stating: "This work waits for its own result")
            producer.map { producer in held[producer] = Set(waits.keys) }
        }
        defer { Self.dependencies.withLock { held in producer.map { producer in held[producer] = nil } } }
        let found = try await waits.concurrentMap { lookup, wait async throws(RenderingError) in (lookup, try await Self.producing(lookup, wait.find).get()) }
        state.withLock { held in held.found.merge(found) { _, latest in latest } }
    }

    static func producing<Value>(_ lookup: Lookup, _ body: () async throws(RenderingError) -> Value) async -> Result<Value, RenderingError> {
        await $current.withValue(nil) { await $producer.withValue(lookup) { await Result(catching: body) } }
    }

    private static func reaches(_ target: Lookup, from lookups: Set<Lookup>, in held: [Lookup: Set<Lookup>]) -> Bool {
        lookups.contains { lookup in lookup == target || reaches(target, from: held[lookup] ?? [], in: held) }
    }

    package static func retrying<Value>(_ body: (SubmissionWaits) async throws(RenderingError) -> Value) async throws(RenderingError) -> Value { try await SubmissionWaits().retrying(body) }

    private func retrying<Value>(_ body: (SubmissionWaits) async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try RenderingError.checkCancellation()
        do throws(RenderingError) { return try await body(self) } catch where blocks(error) {
            try await arrive()
            return try await retrying(body)
        }
    }
}
