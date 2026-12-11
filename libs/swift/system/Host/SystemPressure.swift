internal import AsyncAlgorithms
package import Dispatch

// --- [MODELS] --------------------------------------------------------------------------

package enum SystemPressure: Sendable {
    // --- [MODELS]

    package struct MemoryLevel: OptionSet, Hashable, Sendable {
        package static let normal = Self(rawValue: 1 << 0)
        package static let warning = Self(rawValue: 1 << 1)
        package static let critical = Self(rawValue: 1 << 2)

        package let rawValue: UInt

        package init(rawValue: UInt) {
            self.rawValue = rawValue
        }

        package init(event: DispatchSource.MemoryPressureEvent) {
            let mapping: [(DispatchSource.MemoryPressureEvent, Self)] = [
                (.normal, .normal),
                (.warning, .warning),
                (.critical, .critical),
            ]
            self.init(rawValue: mapping.reduce(0) { mask, entry in event.contains(entry.0) ? mask | entry.1.rawValue : mask })
        }
    }

    // --- [OBSERVATION]

    package static func changes(queue: DispatchQueue = .global()) -> AsyncStream<MemoryLevel> {
        let (levels, continuation) = AsyncStream<MemoryLevel>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: queue)
        source.setEventHandler {
            let level = MemoryLevel(event: source.data)
            if !level.isEmpty { continuation.yield(level) }
        }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return levels
    }

    package static func levels(
        from rawLevels: some AsyncSequence<MemoryLevel, Never> & Sendable
    ) -> some AsyncSequence<MemoryLevel, Never> & Sendable {
        rawLevels.filter { level in !level.isEmpty }.removeDuplicates()
    }
}
