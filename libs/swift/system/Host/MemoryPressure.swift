internal import AsyncAlgorithms
internal import Dispatch
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MemoryPressure: CaseIterable, Comparable, Sendable {
    case normal
    case warning
    case critical

    public static var current: Self {
        get throws(HostError) {
            let query = Sysctl("kern.memorystatus_vm_pressure_level")
            let value = try query.value(as: UInt32.self)
            return try HostError.require(allCases.first { level in level.event.rawValue == UInt(value) }, or: .unrecognized(.sysctl(query.name), String(value)))
        }
    }

    private var event: DispatchSource.MemoryPressureEvent {
        switch self {
        case .normal: .normal
        case .warning: .warning
        case .critical: .critical
        }
    }

    private static let live: some AsyncSequence<MemoryPressure, Never> & Sendable = levels(
        observing: { report in
            let source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: DispatchQueue(label: String(reflecting: MemoryPressure.self)))
            source.setRegistrationHandler { report([]) }
            source.setEventHandler { report(source.data) }
            source.activate()
            return Registration { source.cancel() }
        }, { try? current })

    public static func levels(from least: Self = .normal) -> some AsyncSequence<Self, Never> & Sendable { live.filter { level in level >= least } }

    private struct Reader: Sendable {
        let wake: AsyncStream<Void>.Continuation
        var opening: [MemoryPressure]?
        var before: [MemoryPressure] = []
        var combined: [MemoryPressure] = []
        var after: [MemoryPressure] = []

        mutating func accept(_ levels: [MemoryPressure], opening: Bool) -> AsyncStream<Void>.Continuation? {
            func coalesced(_ values: [MemoryPressure]) -> [MemoryPressure] {
                let unique = values.indices.compactMap { index in values[..<index].contains(values[index]) ? nil : values[index] }
                return unique.last == values.last ? unique : unique + values.suffix(1)
            }
            let notify = opening || (self.opening != nil && combined.isEmpty && after.isEmpty)
            switch levels.count {
            case _ where opening: self.opening = levels
            case 1 where after.last == levels.first: break
            case 1: after = coalesced(after + levels)
            default: (before, combined, after) = (coalesced(before + combined + after), levels, [])
            }
            return notify ? wake : nil
        }

        mutating func take() -> [MemoryPressure] {
            switch opening {
            case nil: return []
            case let opening?:
                defer { self = Reader(wake: wake, opening: []) }
                return opening + before + combined + after
            }
        }
    }

    private struct State: Sendable {
        var readers: [UInt: Reader] = [:]
        var next: UInt = 0
        var generation: UInt?
        var ready = false
        var source: Registration?
    }

    static func levels(
        observing observe: @escaping @Sendable (_ report: @escaping @Sendable (DispatchSource.MemoryPressureEvent) -> Void) -> Registration, _ read: @escaping @Sendable () -> Self?
    ) -> some AsyncSequence<Self, Never> & Sendable {
        let state = Mutex(State())
        return PerIterator {
            let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let (id, first, ready) = state.withLock { held in
                let id = held.next
                held.next &+= 1
                held.generation = held.generation ?? id
                held.readers[id] = Reader(wake: wake)
                return (id, held.generation == id, held.ready)
            }
            wake.onTermination = { _ in
                let retired = state.withLock { held in
                    held.readers[id] = nil
                    let next = held.next
                    return held.readers.isEmpty ? exchange(&held, with: State(next: next)).source : nil
                }
                extendLifetime(retired)
            }
            @Sendable func report(_ event: DispatchSource.MemoryPressureEvent) {
                let recipients = state.withLock { held -> [UInt] in
                    switch (first, held.generation) {
                    case (false, _): return [id]
                    case (true, id?) where !event.isEmpty || !held.ready:
                        held.ready = held.ready || event.isEmpty
                        return Array(held.readers.keys)
                    default: return []
                    }
                }
                let flags = allCases.filter { level in event.contains(level.event) }
                let needsReading = !recipients.isEmpty && (event.isEmpty || flags.count > 1)
                let levels = needsReading ? flags + [read()].compactMap(\.self) : flags
                state.withLock { held in recipients.compactMap { reader in held.readers[reader]?.accept(levels, opening: event.isEmpty) } }.forEach { $0.yield() }
            }
            switch (first, ready) {
            case (true, _):
                let source = observe(report)
                state.withLock { held in held.source = source }
            case (_, true): report([])
            default: break
            }
            return wakes.flatMap { _ in state.withLock { held in held.readers[id]?.take() ?? [] }.async }
        }
    }
}
