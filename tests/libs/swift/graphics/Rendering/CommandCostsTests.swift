internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private struct SimulatedGPU {
    private var costs = CommandCosts()

    mutating func run(_ works: ArraySlice<CommandCosts.Work>, costing cost: (CommandCosts.Work) -> TimeInterval) -> [Range<Int>] {
        switch works.isEmpty {
        case true: return []
        case false:
            let command = works.prefix(costs.count(of: works, within: 0.008))
            costs.record(command, in: command.reduce(0) { total, work in total + cost(work) })
            return [command.indices] + run(works[command.endIndex...], costing: cost)
        }
    }
}

private let photograph = 24_000_000.0

// --- [TESTS] ---------------------------------------------------------------------------

struct CommandCostsTests {
    private static let blurs = (0..<40).map { CommandCosts.Work(.pass("blur \($0 % 4)"), photograph) }[...]
    private static func milliseconds(_ cost: Double) -> (CommandCosts.Work) -> TimeInterval { { work in cost / 1_000 * work.amount / photograph } }

    @Test func sendsAPassNobodyMeasuredInACommandOfItsOwn() {
        var gpu = SimulatedGPU()
        let commands = gpu.run((0..<3).map { CommandCosts.Work(.pass("\($0)")) }[...]) { _ in 0.000_1 }
        #expect(commands == [0..<1, 1..<2, 2..<3])
    }

    @Test(arguments: [(0.1, 40), (1.5, 5), (3, 2), (7.9, 1), (30, 1)]) func fillsEachCommandUpToItsPace(_ cost: Double, _ most: Int) {
        var gpu = SimulatedGPU()
        _ = gpu.run(Self.blurs, costing: Self.milliseconds(cost))
        let commands = gpu.run(Self.blurs, costing: Self.milliseconds(cost))
        expectNoDifference(commands.flatMap(\.self), Array(Self.blurs.indices))
        expectNoDifference(commands.map(\.count), Array(repeating: most, count: Self.blurs.count / most))
    }

    @Test(arguments: [1.0, 1_000]) func aKernelNobodyMeasuredStartsWithinItsPaceAndSoonFillsIt(_ nanoseconds: Double) {
        let (threads, group, pace) = (4_000_000, 256, 0.008)
        func part(of groups: Int) -> CommandCosts.Work { CommandCosts.Work(.pass("kernel"), Double(groups * group)) }
        let commands = Array(
            sequence(state: (costs: CommandCosts(), groups: threads / group)) { state -> TimeInterval? in
                switch state.groups {
                case 0: return nil
                case let left:
                    let groups = max((1...left).prefix { groups in state.costs.permits(part(of: groups), within: pace) }.count, 1)
                    let seconds = part(of: groups).amount * nanoseconds * 1e-9
                    state.costs.record([part(of: groups)], in: seconds)
                    state.groups -= groups
                    return seconds
                }
            })
        #expect(commands[0] == Double(group) * nanoseconds * 1e-9)
        #expect(commands.allSatisfy { $0 <= pace })
        let growth = ceil(log2(Double(threads / group) + 1))
        #expect(Double(commands.count) <= 1.05 * Double(threads) * nanoseconds * 1e-9 / pace + growth)
    }

    @Test func measuresAPassAgainOnceItIsMuchLarger() {
        var gpu = SimulatedGPU()
        let (thumbnail, full) = (CommandCosts.Work(.pass("blur"), 1_000), CommandCosts.Work(.pass("blur"), photograph))
        _ = gpu.run([thumbnail], costing: Self.milliseconds(1))
        let commands = gpu.run([thumbnail, full, full], costing: Self.milliseconds(1))
        #expect(commands == [0..<1, 1..<2, 2..<3])
    }

    @Test func cutsShorterAfterOneCommandThatTookLongerAndFillsUpAgainOnceItIsFast() {
        var gpu = SimulatedGPU()
        _ = gpu.run(Self.blurs, costing: Self.milliseconds(1.5))
        let slowed = gpu.run(Self.blurs, costing: Self.milliseconds(6))
        _ = gpu.run(Self.blurs, costing: Self.milliseconds(1.5))
        let recovered = gpu.run(Self.blurs, costing: Self.milliseconds(1.5))
        expectNoDifference(slowed.map(\.count), [5] + Array(repeating: 1, count: 35))
        expectNoDifference(recovered.map(\.count), Array(repeating: 5, count: 8))
    }

    @Test(arguments: [TimeInterval.nan, .infinity, 0, -1]) func aDurationTheGPUDidNotMeasureKeepsTheLengthOfACommand(_ seconds: TimeInterval) {
        var costs = CommandCosts()
        costs.record(Self.blurs.prefix(4), in: 0.006)
        costs.record(Self.blurs.prefix(4), in: seconds)
        #expect(costs.count(of: Self.blurs, within: 0.008) == 5)
    }
}
