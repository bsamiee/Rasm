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
    public static func changes(from least: Self = .normal, bufferingPolicy: AsyncStream<Self>.Continuation.BufferingPolicy = .bufferingNewest(1)) -> some AsyncSequence<Self, Never> & Sendable {
        let (levels, continuation) = AsyncStream<Self>.makeStream(bufferingPolicy: bufferingPolicy)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .init(allCases.filter { level in level >= least }.map(\.event)))
        source.setEventHandler { continuation.yield(Self(source.data)) }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return levels.removeDuplicates()
    }
}
