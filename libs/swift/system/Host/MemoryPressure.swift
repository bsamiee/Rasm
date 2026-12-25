internal import AsyncAlgorithms
internal import Dispatch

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

    private static func levels(in event: DispatchSource.MemoryPressureEvent) -> [Self] { allCases.filter { level in event.contains(level.event) } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MemoryPressure {
    public static var current: Self {
        get throws(HostError) {
            let query = Sysctl("kern.memorystatus_vm_pressure_level")
            return try HostQuery.sysctl(query.name).require(levels(in: .init(rawValue: UInt(query.value(as: UInt32.self)))).last)
        }
    }

    public static func levels() -> some AsyncSequence<Self, Never> & Sendable {
        let (reports, continuation) = AsyncStream<[Self]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .all)
        source.setEventHandler { continuation.yield(levels(in: source.data)) }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return levels(in: reports) { try? current }
    }

    static func levels(in reports: some AsyncSequence<[Self], Never> & Sendable, now: @escaping @Sendable () -> Self?) -> some AsyncSequence<Self, Never> & Sendable {
        chain([[now()].compactMap(\.self)].async, reports.map { joined in joined + (joined.count > 1 ? [now()].compactMap(\.self) : []) }).flatMap(\.async)
    }
}
