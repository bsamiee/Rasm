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

    init(_ event: DispatchSource.MemoryPressureEvent) { self = Self.allCases.last { level in event.contains(level.event) } ?? .normal }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MemoryPressure {
    public static var current: Self { get throws(HostError) { try Self(DispatchSource.MemoryPressureEvent(rawValue: UInt(Sysctl("kern.memorystatus_vm_pressure_level").value(as: UInt32.self)))) } }

    public static func levels() -> some AsyncSequence<Self, Never> & Sendable {
        let (reports, continuation) = AsyncStream<Self>.makeStream()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .init(allCases.map(\.event)))
        source.setEventHandler { continuation.yield(Self(source.data)) }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return chain([try? current].compactMap(\.self).async, reports)
    }
}
