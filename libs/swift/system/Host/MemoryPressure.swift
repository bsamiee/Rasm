internal import AsyncAlgorithms
internal import Dispatch
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public enum MemoryPressure: CaseIterable, Comparable, Sendable {
    case normal
    case warning
    case critical

    private static let queue = DispatchQueue(label: String(reflecting: MemoryPressure.self))

    private var event: DispatchSource.MemoryPressureEvent {
        switch self {
        case .normal: .normal
        case .warning: .warning
        case .critical: .critical
        }
    }

    public static var current: Self {
        get throws(HostError) {
            let query = Sysctl("kern.memorystatus_vm_pressure_level")
            let value = try query.value(as: UInt32.self)
            return try HostError.require(allCases.first { level in level.event.rawValue == UInt(value) }, or: .unrecognized(.sysctl(query.name), String(value)))
        }
    }

    public static func levels() -> some AsyncSequence<Self, Never> & Sendable {
        levels(
            observing: { report in
                let source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: queue)
                source.setRegistrationHandler { report([]) }
                source.setEventHandler { report(source.data) }
                source.activate()
                return Registration { source.cancel() }
            }, { try? current })
    }

    static func levels(
        observing observe: @escaping @Sendable (_ report: @escaping @Sendable (DispatchSource.MemoryPressureEvent) -> Void) -> Registration, _ read: @escaping @Sendable () -> Self?
    ) -> some AsyncSequence<Self, Never> & Sendable {
        PerIterator {
            AsyncStream<[Self]>(bufferingPolicy: .unbounded, observing: { reports in [observe { event in reports.yield(allCases.filter { level in event.contains(level.event) }) }] }).flatMap {
                levels in (levels + (levels.count == 1 ? [] : [read()].compactMap(\.self))).async
            }
        }
    }
}
