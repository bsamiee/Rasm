internal import Algorithms
internal import Containers
internal import DequeModule
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import OrderedCollections
internal import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct CommandCosts: Sendable {
    enum Kind: Hashable, Sendable {
        case pipeline(any MTLComputePipelineState)
        case pass(String)
        case transfer

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.pipeline(let left), .pipeline(let right)): left === right
            case (.pass(let left), .pass(let right)): left == right
            case (.transfer, .transfer): true
            default: false
            }
        }

        func hash(into hasher: inout Hasher) {
            switch self {
            case .pipeline(let pipeline): hasher.combine(ObjectIdentifier(pipeline))
            case .pass(let name): hasher.combine(name)
            case .transfer: break
            }
        }
    }

    struct Work: Equatable, Sendable {
        let kind: Kind
        let amount: Double

        init(_ kind: Kind, _ amount: Double = 1) {
            self.kind = kind
            self.amount = max(amount, 1)
        }
    }

    private var costs: BoundedCache<Kind, scheduling_cost>

    init(limit: Int = Renderer.Limits().commandCosts) { costs = BoundedCache(capacity: limit) }

    func permits(_ work: Work, within seconds: TimeInterval) -> Bool { scheduling_cost_permits(cost(of: work.kind), work.amount, seconds) != 0 }

    func count(of works: some Collection<Work>, within seconds: TimeInterval) -> Int {
        let times = works.lazy.map { work -> TimeInterval in
            let known = cost(of: work.kind)
            return work.amount > known.proven ? .infinity : scheduling_cost_estimate(known, work.amount)
        }
        let ends = times.reductions { (total: TimeInterval, time: TimeInterval) in total + time }
        return works.isEmpty ? 0 : max(1, ends.enumerated().first { !($0.element <= seconds) }?.offset ?? works.count)
    }

    mutating func record(_ works: some Collection<Work>, in seconds: TimeInterval) -> [Kind] {
        let measured = seconds.isFinite && seconds > 0 ? works[...] : works.prefix(0)
        let samples = measured.lazy.map { [self] work in
            let prior = cost(of: work.kind)
            return (key: work.kind, value: (prior: prior, sum: work.amount, count: 1, largest: work.amount, prediction: scheduling_cost_estimate(prior, work.amount)))
        }
        let groups = OrderedDictionary(samples) { left, right in (left.prior, left.sum + right.sum, left.count + right.count, max(left.largest, right.largest), left.prediction + right.prediction) }
        let (predicted, whole) = groups.values.reduce((0.0, 0.0)) { totals, group in (totals.0 + group.prediction, totals.1 + group.sum) }
        let single = groups.count == 1 && groups.values.first?.count == 1
        let change = predicted.isFinite && predicted > 0 ? seconds / predicted : nil
        return groups.elements.flatMap { kind, group in
            let amount = group.sum / Double(group.count)
            let observed =
                switch change {
                case _ where single: scheduling_cost_observe(group.prior, amount, seconds)
                case _ where group.prior.work == 0: scheduling_cost_observe(group.prior, amount, seconds * amount / whole)
                case let factor?: scheduling_cost_scale(group.prior, factor < 1 ? (factor + 1) / 2 : factor, group.largest)
                case nil: group.prior
                }
            return costs.insert(observed, forKey: kind).displaced.map(\.key)
        }
    }

    private func cost(of kind: Kind) -> scheduling_cost { costs.peek(kind) ?? scheduling_cost() }
}

final class CommandPacer: Sendable {
    private let costs: Mutex<CommandCosts>

    init(limit: Int) { costs = Mutex(CommandCosts(limit: limit)) }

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
