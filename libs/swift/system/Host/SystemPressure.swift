internal import AsyncAlgorithms
public import Dispatch
internal import MemberwiseInit

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum SystemPressure: Sendable {
    @MemberwiseInit(.public) public struct MemoryLevel: OptionSet, Hashable, Sendable {
        public let rawValue: UInt

        public static let normal = Self(rawValue: DispatchSource.MemoryPressureEvent.normal.rawValue)
        public static let warning = Self(rawValue: DispatchSource.MemoryPressureEvent.warning.rawValue)
        public static let critical = Self(rawValue: DispatchSource.MemoryPressureEvent.critical.rawValue)
        public static let all = Self(rawValue: DispatchSource.MemoryPressureEvent.all.rawValue)
    }

    public static func changes(
        matching mask: MemoryLevel = .all, queue: DispatchQueue? = nil, bufferingPolicy: AsyncStream<MemoryLevel>.Continuation.BufferingPolicy = .bufferingNewest(1)
    ) -> some AsyncSequence<MemoryLevel, Never> & Sendable {
        let (events, continuation) = AsyncStream<MemoryLevel>.makeStream(bufferingPolicy: bufferingPolicy)
        switch mask.rawValue {
        case 0: continuation.finish()
        default:
            let source = DispatchSource.makeMemoryPressureSource(eventMask: .init(rawValue: mask.rawValue), queue: queue)
            source.setEventHandler { [weak source] in
                switch source {
                case let active?: continuation.yield(.init(rawValue: active.data.rawValue))
                case nil: ()
                }
            }
            continuation.onTermination = { _ in source.cancel() }
            source.activate()
        }
        return levels(from: events)
    }

    static func levels(from rawLevels: some AsyncSequence<MemoryLevel, Never> & Sendable) -> some AsyncSequence<MemoryLevel, Never> & Sendable {
        rawLevels.filter { level in !level.isEmpty }.removeDuplicates()
    }
}
