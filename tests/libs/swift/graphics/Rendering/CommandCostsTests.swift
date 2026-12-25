internal import CustomDump
internal import Foundation
internal import Synchronization
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private final class SimulatedGPU: Sendable {
    let pacer = CommandPacer()
    private let sent = Mutex<[(range: Range<Int>, seconds: TimeInterval)]>([])

    func run(_ works: [CommandCosts.Work], costing cost: @Sendable (CommandCosts.Work) -> TimeInterval) async throws -> [(range: Range<Int>, seconds: TimeInterval)] {
        func send(_ range: Range<Int>) {
            let seconds = works[range].reduce(0) { total, work in total + cost(work) }
            sent.withLock { $0.append((range, seconds)) }
            pacer.record(works[range], in: seconds)
        }
        sent.withLock { $0 = [] }
        send(try await pacer.sendUntilLast(of: works[...]) { range throws(RenderingError) in send(range) })
        return sent.withLock { $0 }
    }
}

private let photograph = 24_000_000.0

// --- [TESTS] ---------------------------------------------------------------------------

struct CommandCostsTests {
    private static let blurs = (0..<40).map { CommandCosts.Work(.pass("blur \($0 % 4)"), photograph) }
    private static func milliseconds(_ cost: Double) -> @Sendable (CommandCosts.Work) -> TimeInterval { { work in cost / 1_000 * work.amount / photograph } }

    @Test func sendsAPassNobodyMeasuredInACommandOfItsOwn() async throws {
        let commands = try await SimulatedGPU().run((0..<3).map { CommandCosts.Work(.pass("\($0)")) }) { _ in 0.000_1 }
        #expect(commands.map(\.range) == [0..<1, 1..<2, 2..<3])
    }

    @Test(arguments: [(0.1, 1), (1.5, 8), (3, 20), (7.9, 40)]) func endsACommandBeforeThePassThatWouldPassEightMilliseconds(_ cost: Double, _ count: Int) async throws {
        let gpu = SimulatedGPU()
        _ = try await gpu.run(Self.blurs, costing: Self.milliseconds(cost))
        let commands = try await gpu.run(Self.blurs, costing: Self.milliseconds(cost))
        expectNoDifference(commands.flatMap(\.range), Array(Self.blurs.indices))
        expectNoDifference(commands.count, count)
        #expect(commands.allSatisfy { $0.seconds <= 0.008_001 })
    }

    @Test func sendsAPassOverTheTargetAloneAndNothingBesideIt() async throws {
        let gpu = SimulatedGPU()
        _ = try await gpu.run(Self.blurs, costing: Self.milliseconds(30))
        #expect(try await gpu.run(Self.blurs, costing: Self.milliseconds(30)).allSatisfy { $0.range.count == 1 })
    }

    @Test func measuresAPassAgainOnceItIsMuchLarger() async throws {
        let gpu = SimulatedGPU()
        let (thumbnail, full) = (CommandCosts.Work(.pass("blur"), 1_000), CommandCosts.Work(.pass("blur"), photograph))
        _ = try await gpu.run([thumbnail], costing: Self.milliseconds(1))
        #expect(try await gpu.run([thumbnail, full, full], costing: Self.milliseconds(1)).map(\.range) == [0..<1, 1..<2, 2..<3])
    }

    @Test func cutsShorterAfterOneCommandThatTookLonger() async throws {
        let gpu = SimulatedGPU()
        _ = try await gpu.run(Self.blurs, costing: Self.milliseconds(1))
        let slowed = try await gpu.run(Self.blurs, costing: Self.milliseconds(6))
        #expect(slowed.dropFirst().allSatisfy { $0.seconds <= 0.008_001 || $0.range.count == 1 })
    }

    @Test func sendsNothingBehindAFailureOrACancellation() async throws {
        let works = (0..<20).map { CommandCosts.Work(.pass("\($0)")) }
        let failed = Mutex(0)
        await #expect(throws: RenderingError.metal4Unsupported) {
            try await CommandPacer().sendUntilLast(of: works[...]) { range throws(RenderingError) in
                failed.withLock { $0 += 1 }
                try RenderingError.require(range.lowerBound < 2, .parameters)
                throw .metal4Unsupported
            }
        }
        #expect(failed.withLock { $0 } == 1)
        let cancelled = Mutex(0)
        let run = Task {
            try await CommandPacer().sendUntilLast(of: works[...]) { _ throws(RenderingError) in
                cancelled.withLock { $0 += 1 }
                unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
            }
        }
        await #expect(throws: RenderingError.cancelled) { try await run.value }
        #expect(cancelled.withLock { $0 } == 1)
    }
}
