internal import CustomDump
internal import Dispatch
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Host

// --- [FIXTURES] ------------------------------------------------------------------------

private final class PressureSource: Sendable {
    let level = Mutex(MemoryPressure.normal)
    let ended = Atomic(0)
    private let reports = Recorded<@Sendable (DispatchSource.MemoryPressureEvent) -> Void>()

    var levels: some AsyncSequence<MemoryPressure, Never> & Sendable {
        MemoryPressure.levels(
            observing: { [self] report in
                reports.append(report)
                report([])
                return Registration { [self] in _ = ended.add(1, ordering: .relaxed) }
            }, { [self] in level.withLock(\.self) })
    }

    func report(_ event: DispatchSource.MemoryPressureEvent) { reports.elements.forEach { report in report(event) } }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct MemoryPressureTests {
    @Test func aSlowReaderGetsEveryReportInOrder() async {
        let source = PressureSource()
        var levels = source.levels.makeAsyncIterator()
        let opening = await levels.next(isolation: #isolation)
        source.report(.critical)
        source.report(.normal)
        let reported = [await levels.next(isolation: #isolation), await levels.next(isolation: #isolation)]
        expectNoDifference([opening] + reported, [.normal, .critical, .normal])
    }

    @Test func levelsReportedTogetherEndWithTheOneInForce() async {
        let source = PressureSource()
        var levels = source.levels.makeAsyncIterator()
        _ = await levels.next(isolation: #isolation)
        source.level.withLock { level in level = .warning }
        source.report([.normal, .critical])
        let reported = [await levels.next(isolation: #isolation), await levels.next(isolation: #isolation), await levels.next(isolation: #isolation)]
        expectNoDifference(reported, [.normal, .critical, .warning])
    }

    @Test func aReaderThatLeavesEndsItsOwnSourceAlone() async {
        let source = PressureSource()
        var staying = source.levels.makeAsyncIterator()
        var leaving = Optional(source.levels.makeAsyncIterator())
        let openings = [await staying.next(isolation: #isolation), await leaving?.next(isolation: #isolation)]
        leaving = nil
        let ended = source.ended.load(ordering: .relaxed)
        source.report(.critical)
        let next = await staying.next(isolation: #isolation)
        #expect((openings, ended, next) == ([.normal, .normal], 1, .critical))
    }
}
