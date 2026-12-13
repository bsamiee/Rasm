import CustomDump
import Dispatch
import Testing

@testable import Host

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite struct SystemPressureTests {
    @Test func filtersEmptyMemoryPressureEventsAndDeduplicatesConsecutiveLevels() async {
        let rawEvents: [DispatchSource.MemoryPressureEvent] = [[], .normal, .normal, .warning, [.warning, .critical], [.warning, .critical], .critical]
        let (stream, continuation) = AsyncStream<SystemPressure.MemoryLevel>.makeStream()
        rawEvents.forEach { event in continuation.yield(.init(rawValue: event.rawValue)) }
        continuation.finish()

        let observed = await SystemPressure.levels(from: stream).reduce(into: []) { list, level in list.append(level) }
        expectNoDifference(observed, [.normal, .warning, [.warning, .critical], .critical])
    }
}
