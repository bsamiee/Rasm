internal import Algorithms
internal import Containers
internal import Foundation
internal import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct CommandCosts: Sendable {
    enum Kind: Hashable, Sendable {
        case pipeline(ObjectIdentifier)
        case pass(String)
        case transfer
    }

    struct Work: Equatable, Sendable {
        let kind: Kind
        let amount: Double

        init(_ kind: Kind, _ amount: Double = 1) {
            self.kind = kind
            self.amount = max(amount, 1)
        }
    }

    private static let trial = (first: 4_096.0, growth: 4.0)

    private var costs = BoundedCache<Kind, scheduling_cost>(capacity: 1_024)

    private func cost(of kind: Kind) -> scheduling_cost { costs.peek(kind) ?? scheduling_cost() }

    private func expected(_ work: Work) -> TimeInterval { scheduling_cost_estimate(cost(of: work.kind), work.amount) }

    func permits(_ work: Work, within seconds: TimeInterval) -> Bool {
        let cost = cost(of: work.kind)
        return switch cost.work > 0 {
        case true: scheduling_cost_permits(cost, work.amount, seconds) != 0 || (work.amount <= Self.trial.growth * cost.proven && expected(work) <= seconds)
        case false: work.amount <= Self.trial.first
        }
    }

    func count(of works: some Collection<Work>, within seconds: TimeInterval) -> Int {
        let times = works.lazy.map { work -> TimeInterval in work.amount > cost(of: work.kind).proven ? .infinity : expected(work) }
        let ends = times.reductions { (total: TimeInterval, time: TimeInterval) in total + time }
        return max(min(works.count, 1), ends.prefix { end in end <= seconds }.count)
    }

    mutating func record(_ works: some Collection<Work>, in seconds: TimeInterval) {
        let predicted = works.reduce(0) { total, work in total + expected(work) }
        let whole = works.reduce(0) { total, work in total + work.amount }
        let change = seconds / predicted
        (seconds.isFinite && seconds > 0 ? Dictionary(grouping: works, by: \.kind) : [:]).forEach { kind, alike in
            let prior = cost(of: kind)
            let amount = alike.reduce(0) { total, work in total + work.amount } / Double(alike.count)
            costs[kind] =
                switch (prior.work > 0, works.count, predicted.isFinite) {
                case (false, _, _), (true, 1, _): scheduling_cost_observe(prior, amount, seconds * amount / whole)
                case (true, _, true): scheduling_cost_scale(prior, change < 1 ? (change + 1) / 2 : change, alike.reduce(0) { most, work in max(most, work.amount) })
                case (true, _, false): prior
                }
        }
    }
}

final class CommandPacer: Sendable {
    private let costs = Mutex(CommandCosts())

    func record(_ works: some Collection<CommandCosts.Work>, in seconds: TimeInterval) { costs.withLock { $0.record(works, in: seconds) } }

    func next(of passes: some Collection<PreparedPass>, within seconds: TimeInterval) -> (command: [PreparedPass], rest: [PreparedPass]) {
        costs.withLock { costs in
            let parts = passes.first?.split { work in costs.permits(work, within: seconds) } ?? passes.prefix(1).map(\.self)
            let passes = parts + passes.dropFirst()
            let end = costs.count(of: passes.map(\.work), within: seconds)
            return (Array(passes[..<end]), Array(passes[end...]))
        }
    }
}
