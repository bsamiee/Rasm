internal import AsyncAlgorithms
internal import Concurrency
internal import Dispatch
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum MemoryPressure: CaseIterable, Comparable, Sendable {
    case normal
    case warning
    case critical

    private var event: DispatchSource.MemoryPressureEvent {
        switch self {
        case .normal: .normal
        case .warning: .warning
        case .critical: .critical
        }
    }

    private static let levelsByMask = Dictionary(uniqueKeysWithValues: allCases.map { ($0.event.rawValue, $0) })

    public static var current: Self {
        get throws(HostError) {
            let query = Sysctl("kern.memorystatus_vm_pressure_level")
            let value = try query.value(as: UInt32.self)
            return try HostError.require(levelsByMask[UInt(value)], or: .unrecognized(.sysctl(query.name), String(value)))
        }
    }

    private static let live: some AsyncSequence<Result<MemoryPressure, HostError>, Never> & Sendable = observations(
        observing: { report in
            let source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: DispatchSerialQueue(label: String(reflecting: MemoryPressure.self)))
            source.setRegistrationHandler { report([]) }
            source.setEventHandler { report(source.data) }
            source.activate()
            return Registration { source.cancel() }
        }, { () throws(HostError) in try current })

    public static func observations() -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable { live }

    public static func levels(from least: Self = .normal) -> some AsyncSequence<Self, Never> & Sendable { live.compactMap { $0.success }.filter { $0 >= least } }

    private enum Report: Sendable {
        case opening(Result<MemoryPressure, HostError>)
        case single(MemoryPressure)
        case combined([Result<MemoryPressure, HostError>])

        init(_ event: DispatchSource.MemoryPressureEvent, read: () throws(HostError) -> MemoryPressure) {
            switch MemoryPressure.levelsByMask[event.rawValue] {
            case let level?: self = .single(level)
            case nil:
                let sample = Result(catching: read)
                self = event.isEmpty ? .opening(sample) : .combined(MemoryPressure.allCases.filter { event.contains($0.event) }.map(Result.success) + [sample])
            }
        }
    }

    private struct History: Sendable {
        var order: [Result<MemoryPressure, HostError>] = []
        var last: Result<MemoryPressure, HostError>?

        func appending(_ sample: Result<MemoryPressure, HostError>) -> Self {
            let known = order.contains { $0.success == sample.success }
            return Self(order: known ? order : order + [sample], last: sample)
        }

        func appending(_ levels: [Result<MemoryPressure, HostError>]) -> Self { levels.reduce(self) { history, sample in history.appending(sample) } }

        var levels: [Result<MemoryPressure, HostError>] {
            switch last {
            case let level? where level != order.last: order + [level]
            default: order
            }
        }
    }

    private struct Pending: Sendable {
        var opening: [Result<MemoryPressure, HostError>]?
        var before = History()
        var combined: [Result<MemoryPressure, HostError>] = []
        var after = History()

        mutating func accept(_ report: Report, waking reader: AsyncStream<Void>.Continuation) -> AsyncStream<Void>.Continuation? {
            let waiting = opening != nil && combined.isEmpty && after.last == nil ? reader : nil
            switch report {
            case .opening(let sample):
                opening = [sample]
                return reader
            case .single(let level): after = after.appending(.success(level))
            case .combined(let levels):
                before = before.appending(combined).appending(after.levels)
                (combined, after) = (levels, History())
            }
            return waiting
        }

        var levels: [Result<MemoryPressure, HostError>] { (opening ?? []) + before.levels + combined + after.levels }
    }

    private final class Reader: Sendable {
        let wake: AsyncStream<Void>.Continuation
        private let pending = Mutex(Pending())

        init(_ wake: AsyncStream<Void>.Continuation) { self.wake = wake }

        func accept(_ report: Report) { pending.withLock { $0.accept(report, waking: wake) }?.yield() }

        func take() -> [Result<MemoryPressure, HostError>] { pending.withLock { exchange(&$0, with: Pending(opening: [])) }.levels }
    }

    private struct State: Sendable {
        enum Opening: Sendable { case start, wait, sample }

        var readers: [UInt: Reader] = [:]
        var next: UInt = 0
        var generation: UInt = 0
        var ready = false
        var source: Registration?

        mutating func join(_ reader: Reader) -> (UInt, Opening) {
            let id = next
            next &+= 1
            readers[id] = reader
            return (id, id == generation ? .start : ready ? .sample : .wait)
        }

        mutating func leave(_ id: UInt) -> (Reader?, Registration?) {
            let reader = readers.removeValue(forKey: id)
            let generation = next
            return (reader, readers.isEmpty ? exchange(&self, with: State(next: generation, generation: generation)).source : nil)
        }

        mutating func recipients(_ id: UInt, for event: DispatchSource.MemoryPressureEvent) -> Dictionary<UInt, Reader>.Values? {
            let current = id == generation && (event.isEmpty ? !ready : !event.isDisjoint(with: .all))
            ready = ready || (current && event.isEmpty)
            return current ? readers.values : nil
        }
    }

    static func observations(
        observing observe: @escaping @Sendable (_ report: @escaping @Sendable (DispatchSource.MemoryPressureEvent) -> Void) -> Registration, _ read: @escaping @Sendable () throws(HostError) -> Self
    ) -> some AsyncSequence<Result<Self, HostError>, Never> & Sendable {
        let state = Mutex(State())
        return PerIterator {
            let (wakes, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let reader = Reader(wake)
            let (id, opening) = state.withLock { $0.join(reader) }
            wake.onTermination = { _ in extendLifetime(state.withLock { $0.leave(id) }) }
            switch opening {
            case .start:
                let source = observe { event in
                    let readers = state.withLock { $0.recipients(id, for: event) }
                    lazy var report = Report(event.intersection(.all), read: read)
                    readers?.forEach { $0.accept(report) }
                }
                state.withLock { $0.source = source }
            case .sample: reader.accept(Report([], read: read))
            case .wait: break
            }
            return wakes.flatMap { _ in reader.take().async }
        }
    }
}
