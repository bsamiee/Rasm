internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Dispatch
internal import Encoding
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private final class PressureSource: Sendable {
    let level = Mutex<MemoryPressure?>(.normal)
    let readings = Recorded<MemoryPressure?>()
    let reports = Recorded<@Sendable (DispatchSource.MemoryPressureEvent) -> Void>()
    let ended = Atomic(0)
    let installed = Deferred<Void, Never>()

    var levels: some AsyncSequence<MemoryPressure, Never> & Sendable {
        MemoryPressure.observations(
            observing: { [self] report in
                reports.append(report)
                installed.resolve()
                return Registration { [self] in _ = ended.add(1, ordering: .relaxed) }
            },
            { [weak self] () throws(HostError) in
                let sample = self?.level.withLock(\.self)
                self?.readings.append(sample)
                return try HostError.require(sample, or: .absent(.systemLoad))
            }
        ).compactMap(\.success)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MemoryPressureTests {
    private let source = PressureSource()

    @Test func readersShareOneSourceAndOneSettlementButOpenIndependently() async throws {
        let levels = source.levels
        #expect(source.reports.elements.isEmpty)
        do {
            var first = levels.makeAsyncIterator()
            let report = try #require(source.reports.elements.first)
            #expect(source.readings.elements.isEmpty)
            report([])
            source.level.withLock { level in level = .warning }
            var second = levels.makeAsyncIterator()
            #expect(source.reports.elements.count == 1)
            report(.critical)
            report(.normal)
            report([.normal, .warning])
            let openings = [await first.next(isolation: #isolation), await second.next(isolation: #isolation)]
            expectNoDifference(openings, [.normal, .warning])
            let expected: [MemoryPressure] = [.critical, .normal, .normal, .warning, .warning]
            await expected.async.forEach { level in
                #expect(await first.next(isolation: #isolation) == level)
                #expect(await second.next(isolation: #isolation) == level)
            }
            expectNoDifference(source.readings.elements, [.normal, .warning, .warning])
        }
        #expect(source.ended.load(ordering: .relaxed) == 1)
        extendLifetime(levels)
    }

    @Test func aStalledReaderKeepsTheFirstOccurrenceOfEachLevelAndTheReturn() async throws {
        let levels = source.levels
        var survivor = levels.makeAsyncIterator()
        let opened = Deferred<Void, Never>()
        async let first = levels.first { level in
            opened.resolve()
            return level == .critical
        }
        let report = try #require(source.reports.elements.first)
        report([])
        #expect(await survivor.next(isolation: #isolation) == .normal)
        try await opened.value()
        report(.critical)
        let settled = await first
        #expect(settled == .critical)
        #expect(source.ended.load(ordering: .relaxed) == 0)
        (0..<100).forEach { _ in report(.critical) }
        report(.normal)
        report(.warning)
        report(.normal)
        await [MemoryPressure.critical, .normal, .warning, .normal].async.forEach { level in #expect(await survivor.next(isolation: #isolation) == level) }
    }

    @Test(arguments: [([], [nil]), ([.zero], [.normal, nil])] as [([UInt], [MemoryPressure?])]) func cancellationRetiresTheLastSourceAndRejectsItsLateReports(
        masks: [UInt], expected: [MemoryPressure?]
    ) async throws {
        let levels = source.levels
        let reading = Task { await levels.first { $0 == .critical } }
        defer {
            reading.cancel()
            _ = await reading.value
        }
        try await source.installed.value()
        let stale = try #require(source.reports.elements.first)
        masks.forEach { stale(.init(rawValue: $0)) }
        reading.cancel()
        #expect(await reading.value == nil)
        #expect(source.ended.load(ordering: .relaxed) == 1)
        source.level.withLock { level in level = nil }
        var current = levels.makeAsyncIterator()
        #expect(source.reports.elements.count == 2)
        let report = try #require(source.reports.elements.last)
        stale([])
        stale([.warning, .critical])
        report(.normal)
        report([])
        #expect(await current.next(isolation: #isolation) == .normal)
        expectNoDifference(source.readings.elements, expected)
    }

    @Test func separateSequencesOwnSeparateRegistrations() async throws {
        var staying = source.levels.makeAsyncIterator()
        do {
            var leaving = source.levels.makeAsyncIterator()
            let reports = source.reports.elements
            try #require(reports.count == 2)
            reports.forEach { report in report([]) }
            #expect(await leaving.next(isolation: #isolation) == .normal)
            #expect(await staying.next(isolation: #isolation) == .normal)
            reports[1](.warning)
            reports[0](.critical)
            #expect(await leaving.next(isolation: #isolation) == .warning)
        }
        #expect(source.ended.load(ordering: .relaxed) == 1)
        #expect(await staying.next(isolation: #isolation) == .critical)
    }
}
