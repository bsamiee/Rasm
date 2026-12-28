internal import Algorithms
internal import Concurrency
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

    let target: TimeInterval
    private var costs = BoundedCache<Kind, (seconds: TimeInterval, measured: Double)>(capacity: 1_024)

    init(target: TimeInterval = TimeInterval(scheduling_pace_frame.command)) { self.target = target }

    func count(of works: some Collection<Work>) -> Int {
        let minimum = min(works.count, 1)
        let cumulative = works.lazy.map(expected).reductions { total, cost in total + cost }
        return max(minimum, cumulative.prefix { $0 <= target }.count)
    }

    private func expected(_ work: Work) -> TimeInterval {
        costs.peek(work.kind).flatMap { cost in cost.measured >= 262_144 || work.amount <= 8 * cost.measured ? cost.seconds * work.amount : nil } ?? .infinity
    }

    mutating func record(_ works: some Collection<Work>, in seconds: TimeInterval) {
        let took = max(seconds, 1e-7)
        let known = max(works.reduce(0) { total, work in total + expected(work) }, 1e-7)
        let change = max(took, known) > 0.25 * target ? max(took / known, (took / known + 1) / 2) : 1
        let amounts = Dictionary(works.lazy.map { ($0.kind, $0.amount) }) { total, amount in total + amount }
        amounts.forEach { kind, amount in
            let before = costs.peek(kind)
            let learned = before.flatMap { cost in known.isFinite ? cost.seconds * change : nil }
            costs[kind] = (learned ?? took / (amount * Double(amounts.count)), max(before?.measured ?? 0, amount))
        }
    }
}

final class CommandPacer: Sendable {
    private let costs: Mutex<CommandCosts>

    init(_ costs: CommandCosts = CommandCosts()) { self.costs = Mutex(costs) }

    func record(_ works: some Collection<CommandCosts.Work>, in seconds: TimeInterval) { costs.withLock { $0.record(works, in: seconds) } }

    func sendsAtOnce(_ works: [CommandCosts.Work]) -> Bool { costs.withLock { $0.count(of: works) } == works.count }

    func sendUntilLast(of works: ArraySlice<CommandCosts.Work>, _ send: (Range<Int>) async throws(RenderingError) -> Void) async throws(RenderingError) -> Range<Int> {
        let end = works.startIndex + costs.withLock { $0.count(of: works) }
        switch end {
        case works.endIndex: return works.indices
        default:
            try RenderingError.checkCancellation()
            try await send(works.startIndex..<end)
            return try await sendUntilLast(of: works[end...], send)
        }
    }
}
