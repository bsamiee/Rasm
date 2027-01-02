internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Rendering

// --- [FIXTURES] ------------------------------------------------------------------------

private let photograph = 24_000_000.0

extension CommandCosts {
    fileprivate mutating func run(_ works: ArraySlice<Work>, costing cost: (Work) -> TimeInterval) -> [Range<Int>] {
        let command = works.prefix(count(of: works, within: 0.008))
        _ = record(command, in: command.reduce(0) { total, work in total + cost(work) })
        return command.isEmpty ? [] : [command.indices] + run(works[command.endIndex...], costing: cost)
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct CommandCostsTests {
    private static let blurs = (0..<40).map { CommandCosts.Work(.pass("blur \($0 % 4)"), photograph) }[...]

    private static func milliseconds(_ cost: Double) -> (CommandCosts.Work) -> TimeInterval { { work in cost / 1_000 * work.amount / photograph } }

    @Test func anUnknownBudgetStillSendsOneMeasuredPassWhenThereIsWork() {
        var costs = CommandCosts()
        _ = costs.record(Self.blurs.prefix(4), in: 0.006)
        #expect(costs.count(of: Self.blurs.prefix(0), within: .nan) == 0)
        #expect(costs.count(of: Self.blurs, within: .nan) == 1)
    }

    @Test func sendsAPassNobodyMeasuredInACommandOfItsOwn() {
        var gpu = CommandCosts()
        let commands = gpu.run((0..<3).map { CommandCosts.Work(.pass("\($0)")) }[...]) { _ in 0.000_1 }
        #expect(commands == [0..<1, 1..<2, 2..<3])
    }

    @Test(arguments: [(0.1, 40), (1.5, 5), (3, 2), (7.9, 1), (30, 1)]) func fillsEachCommandUpToItsPace(_ cost: Double, _ most: Int) {
        var gpu = CommandCosts()
        _ = gpu.run(Self.blurs, costing: Self.milliseconds(cost))
        let commands = gpu.run(Self.blurs, costing: Self.milliseconds(cost))
        expectNoDifference(commands.flatMap(\.self), Array(Self.blurs.indices))
        expectNoDifference(commands.map(\.count), Array(repeating: most, count: Self.blurs.count / most))
    }

    @Test(arguments: [1.0, 1_000]) func aKernelNobodyMeasuredStartsWithinItsPaceAndSoonFillsIt(_ nanoseconds: Double) {
        let (threads, group, pace) = (4_000_000, 256, 0.008)
        func part(of groups: Int) -> CommandCosts.Work { CommandCosts.Work(.pass("kernel"), Double(groups * group)) }
        let commands = Array(
            sequence(state: (costs: CommandCosts(), groups: 0..<(threads / group))) { state -> TimeInterval? in
                state.groups.first.map { start in
                    let groups = max(state.groups.prefix { end in state.costs.permits(part(of: end - start + 1), within: pace) }.count, 1)
                    let work = part(of: groups)
                    let seconds = work.amount * nanoseconds * 1e-9
                    _ = state.costs.record([work], in: seconds)
                    state.groups = state.groups.dropFirst(groups)
                    return seconds
                }
            })
        #expect(commands[0] == Double(group) * nanoseconds * 1e-9)
        #expect(commands.allSatisfy { $0 <= pace })
        let growth = ceil(log2(Double(threads / group) + 1))
        #expect(Double(commands.count) <= 1.05 * Double(threads) * nanoseconds * 1e-9 / pace + growth)
    }

    @Test func measuresAPassAgainOnceItIsMuchLarger() {
        var gpu = CommandCosts()
        let (thumbnail, full) = (CommandCosts.Work(.pass("blur"), 1_000), CommandCosts.Work(.pass("blur"), photograph))
        _ = gpu.run([thumbnail], costing: Self.milliseconds(1))
        let commands = gpu.run([thumbnail, full, full], costing: Self.milliseconds(1))
        #expect(commands == [0..<1, 1..<2, 2..<3])
    }

    @Test func cutsShorterAfterOneCommandThatTookLongerAndFillsUpAgainOnceItIsFast() {
        var gpu = CommandCosts()
        let commands = [1.5, 6, 1.5, 1.5].map { cost in gpu.run(Self.blurs, costing: Self.milliseconds(cost)) }
        expectNoDifference(commands[1].map(\.count), [5] + Array(repeating: 1, count: Self.blurs.count - 5))
        expectNoDifference(commands[3].map(\.count), Array(repeating: 5, count: Self.blurs.count / 5))
    }

    @Test(arguments: [TimeInterval.nan, .infinity, 0, -1]) func aDurationTheGPUDidNotMeasureKeepsTheLengthOfACommand(_ seconds: TimeInterval) {
        var costs = CommandCosts()
        _ = costs.record(Self.blurs.prefix(4), in: 0.006)
        _ = costs.record(Self.blurs.prefix(4), in: seconds)
        #expect(costs.count(of: Self.blurs, within: 0.008) == 5)
    }
}
