import CustomDump
import Dispatch
import Testing

@testable import Host

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct SystemPressureTests {
    @Test
    func mapsMemoryPressureEventsToOptionSetAndDeduplicatesConsecutiveLevels() async {
        let rawEvents: [DispatchSource.MemoryPressureEvent] = [
            [],
            .normal,
            .normal,
            .warning,
            [.warning, .critical],
            [.warning, .critical],
            .critical,
        ]
        let (stream, continuation) = AsyncStream<SystemPressure.MemoryLevel>.makeStream()
        for event in rawEvents {
            continuation.yield(SystemPressure.MemoryLevel(event: event))
        }
        continuation.finish()

        let observed = await SystemPressure.levels(from: stream).reduce(into: []) { list, level in
            list.append(level)
        }
        expectNoDifference(
            observed,
            [
                .normal,
                .warning,
                [.warning, .critical],
                .critical,
            ],
        )
    }
}
