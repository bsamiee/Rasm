internal import Algorithms
internal import Containers
internal import DequeModule
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct CommandCosts: Sendable {
    enum Kind: Hashable, Sendable {
        case pipeline(any MTLComputePipelineState)
        case pass(String)
        case transfer

        private var identity: AnyHashable {
            switch self {
            case .pipeline(let pipeline): ObjectIdentifier(pipeline)
            case .pass(let name): name
            case .transfer: 0
            }
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }

        func hash(into hasher: inout Hasher) { hasher.combine(identity) }
    }

    struct Work: Equatable, Sendable {
        let kind: Kind
        let amount: Double

        init(_ kind: Kind, _ amount: Double = 1) {
            self.kind = kind
            self.amount = max(amount, 1)
        }
    }

    private var costs = BoundedCache<Kind, scheduling_cost>(capacity: 1_024)

    private func cost(of kind: Kind) -> scheduling_cost { costs.peek(kind) ?? scheduling_cost() }

    func permits(_ work: Work, within seconds: TimeInterval) -> Bool { scheduling_cost_permits(cost(of: work.kind), work.amount, seconds) != 0 }

    func count(of works: some Collection<Work>, within seconds: TimeInterval) -> Int {
        let times = works.lazy.map { work -> TimeInterval in
            let known = cost(of: work.kind)
            return work.amount > known.proven ? .infinity : scheduling_cost_estimate(known, work.amount)
        }
        let ends = times.reductions { (total: TimeInterval, time: TimeInterval) in total + time }
        return max(min(works.count, 1), ends.enumerated().first { !($0.element <= seconds) }?.offset ?? works.count)
    }

    mutating func record(_ works: some Collection<Work>, in seconds: TimeInterval) -> [Kind] {
        let works = seconds.isFinite && seconds > 0 ? Array(works) : []
        let (predicted, whole) = works.reduce((0.0, 0.0)) { totals, work in (totals.0 + scheduling_cost_estimate(cost(of: work.kind), work.amount), totals.1 + work.amount) }
        let change = seconds / predicted
        return Dictionary(grouping: works, by: \.kind).flatMap { kind, alike in
            let prior = cost(of: kind)
            let amount = alike.reduce(0) { total, work in total + work.amount } / Double(alike.count)
            let observed =
                switch (prior.work > 0, works.count, predicted.isFinite) {
                case (false, _, _), (true, 1, _): scheduling_cost_observe(prior, amount, seconds * amount / whole)
                case (true, _, true): scheduling_cost_scale(prior, change < 1 ? (change + 1) / 2 : change, alike.reduce(0) { most, work in max(most, work.amount) })
                case (true, _, false): prior
                }
            return costs.insert(observed, forKey: kind).displaced.map(\.key)
        }
    }
}

final class CommandPacer: Sendable {
    private let costs = Mutex(CommandCosts())

    func record(_ works: some Collection<CommandCosts.Work>, in seconds: TimeInterval) { extendLifetime(costs.withLock { costs in costs.record(works, in: seconds) }) }

    func next(of pending: inout Deque<PreparedPass>, within seconds: TimeInterval) -> [PreparedPass] {
        costs.withLock { costs in
            pending.prepend(contentsOf: pending.popFirst()?.split { work in costs.permits(work, within: seconds) } ?? [])
            let count = costs.count(of: pending.lazy.map(\.work), within: seconds)
            defer { pending.removeFirst(count) }
            return Array(pending.prefix(count))
        }
    }
}
