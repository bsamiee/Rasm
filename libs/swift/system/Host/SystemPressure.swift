internal import AsyncAlgorithms
public import Dispatch
internal import Encoding

// --- [MODELS] --------------------------------------------------------------------------

public enum SystemPressure: Sendable {
    // --- [CONFIGURATION]

    public struct ObservationOptions: Sendable {
        public var mask: MemoryLevel
        public var queue: DispatchQueue?
        public var bufferingPolicy: AsyncStream<MemoryLevel>.Continuation.BufferingPolicy

        public init(mask: MemoryLevel = .all, queue: DispatchQueue? = nil, bufferingPolicy: AsyncStream<MemoryLevel>.Continuation.BufferingPolicy = .bufferingNewest(1)) {
            self.mask = mask
            self.queue = queue
            self.bufferingPolicy = bufferingPolicy
        }
    }

    // --- [MODELS]

    @OptionSet<UInt> public struct MemoryLevel {
        public static let normal = Self(rawValue: DispatchSource.MemoryPressureEvent.normal.rawValue)
        public static let warning = Self(rawValue: DispatchSource.MemoryPressureEvent.warning.rawValue)
        public static let critical = Self(rawValue: DispatchSource.MemoryPressureEvent.critical.rawValue)
        public static let all = Self(rawValue: DispatchSource.MemoryPressureEvent.all.rawValue)
    }

    // --- [OBSERVATION]

    public static func changes(options: ObservationOptions) -> some AsyncSequence<MemoryLevel, Never> & Sendable {
        let (events, continuation) = AsyncStream<MemoryLevel>.makeStream(bufferingPolicy: options.bufferingPolicy)
        switch options.mask.rawValue {
        case 0: continuation.finish()
        default:
            let source = DispatchSource.makeMemoryPressureSource(eventMask: .init(rawValue: options.mask.rawValue), queue: options.queue)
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

    public static func changes(matching mask: MemoryLevel = .all, queue: DispatchQueue? = nil) -> some AsyncSequence<MemoryLevel, Never> & Sendable {
        changes(options: ObservationOptions(mask: mask, queue: queue))
    }

    static func levels(from rawLevels: some AsyncSequence<MemoryLevel, Never> & Sendable) -> some AsyncSequence<MemoryLevel, Never> & Sendable {
        rawLevels.filter { level in !level.isEmpty }.removeDuplicates()
    }
}
