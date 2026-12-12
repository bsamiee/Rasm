internal import AsyncAlgorithms
public import Dispatch

// --- [MODELS] --------------------------------------------------------------------------

public enum SystemPressure: Sendable {
    // --- [MODELS]

    public struct MemoryLevel: OptionSet, Hashable, Sendable {
        public static let normal = Self(rawValue: DispatchSource.MemoryPressureEvent.normal.rawValue)
        public static let warning = Self(rawValue: DispatchSource.MemoryPressureEvent.warning.rawValue)
        public static let critical = Self(rawValue: DispatchSource.MemoryPressureEvent.critical.rawValue)
        public static let all = Self(rawValue: DispatchSource.MemoryPressureEvent.all.rawValue)

        public let rawValue: UInt

        public init(rawValue: UInt) { self.rawValue = rawValue }
    }

    // --- [OBSERVATION]

    public static func changes(matching mask: MemoryLevel = .all, queue: DispatchQueue? = nil) -> some AsyncSequence<MemoryLevel, Never> & Sendable {
        let (events, continuation) = AsyncStream<MemoryLevel>.makeStream(bufferingPolicy: .bufferingNewest(1))
        switch mask.isEmpty {
        case true: continuation.finish()
        case false:
            let source = DispatchSource.makeMemoryPressureSource(eventMask: .init(rawValue: mask.rawValue), queue: queue)
            source.setEventHandler { [weak source] in _ = source.map { source in continuation.yield(.init(rawValue: source.data.rawValue)) } }
            continuation.onTermination = { _ in source.cancel() }
            source.activate()
        }
        return levels(from: events)
    }

    static func levels(from rawLevels: some AsyncSequence<MemoryLevel, Never> & Sendable) -> some AsyncSequence<MemoryLevel, Never> & Sendable {
        rawLevels.filter { level in !level.isEmpty }.removeDuplicates()
    }
}
