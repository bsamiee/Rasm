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

    @Test(arguments: [(0.1, 40), (1.5, 5), (3, 2), (7.9, 1), (30, 1)]) func fillsEachCommandUpToEightMilliseconds(_ cost: Double, _ most: Int) async throws {
        let gpu = SimulatedGPU()
        _ = try await gpu.run(Self.blurs, costing: Self.milliseconds(cost))
        let commands = try await gpu.run(Self.blurs, costing: Self.milliseconds(cost))
        expectNoDifference(commands.flatMap(\.range), Array(Self.blurs.indices))
        expectNoDifference(commands.map(\.range.count), Array(repeating: most, count: Self.blurs.count / most))
    }

    @Test func measuresAPassAgainOnceItIsMuchLarger() async throws {
        let gpu = SimulatedGPU()
        let (thumbnail, full) = (CommandCosts.Work(.pass("blur"), 1_000), CommandCosts.Work(.pass("blur"), photograph))
        _ = try await gpu.run([thumbnail], costing: Self.milliseconds(1))
        #expect(try await gpu.run([thumbnail, full, full], costing: Self.milliseconds(1)).map(\.range) == [0..<1, 1..<2, 2..<3])
    }

    @Test func cutsShorterAfterOneCommandThatTookLongerAndFillsUpAgainOnceItIsFast() async throws {
        let gpu = SimulatedGPU()
        _ = try await gpu.run(Self.blurs, costing: Self.milliseconds(1.5))
        let slowed = try await gpu.run(Self.blurs, costing: Self.milliseconds(6))
        _ = try await gpu.run(Self.blurs, costing: Self.milliseconds(1.5))
        let recovered = try await gpu.run(Self.blurs, costing: Self.milliseconds(1.5))
        expectNoDifference(slowed.map(\.range.count), [5] + Array(repeating: 1, count: 35))
        expectNoDifference(recovered.map(\.range.count), Array(repeating: 5, count: 8))
    }

    @Test func sendsNothingBehindACancellation() async throws {
        let sent = Mutex(0)
        let run = Task {
            try await CommandPacer().sendUntilLast(of: (0..<20).map { CommandCosts.Work(.pass("\($0)")) }[...]) { _ throws(RenderingError) in
                sent.withLock { $0 += 1 }
                unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() }
            }
        }
        await #expect(throws: RenderingError.cancelled) { try await run.value }
        #expect(sent.withLock { $0 } == 1)
    }
}
