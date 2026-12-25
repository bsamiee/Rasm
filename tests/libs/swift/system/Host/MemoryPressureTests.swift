internal import AsyncAlgorithms
internal import CustomDump
internal import Testing

@testable internal import Host

// --- [TESTS] ---------------------------------------------------------------------------

struct MemoryPressureTests {
    @Test(
        arguments: [([[.warning], [.normal], [.warning]], [.normal, .warning, .normal, .warning]), ([[.normal, .warning]], [.normal, .normal, .warning, .normal])]
            as [([[MemoryPressure]], [MemoryPressure])]) func passesOnEachRiseAndEachReturnToNormal(reports: [[MemoryPressure]], levels: [MemoryPressure]) async
    {
        let passed = await Array(MemoryPressure.levels(in: reports.async) { .normal })
        expectNoDifference(passed, levels)
    }
}
