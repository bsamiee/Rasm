internal import CustomDump
internal import Dispatch
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct MemoryPressureTests {
    @Test(arguments: [(1, .normal), (2, .warning), (4, .critical), (6, .critical)] as [(UInt, MemoryPressure)]) func readsTheHighestLevelOfAnEvent(event: UInt, level: MemoryPressure) {
        expectNoDifference(MemoryPressure(DispatchSource.MemoryPressureEvent(rawValue: event)), level)
    }
}
