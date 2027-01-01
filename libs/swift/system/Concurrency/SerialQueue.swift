private import DequeModule

// --- [TYPES] ---------------------------------------------------------------------------

package struct SerialQueue<Work: Sendable>: Sendable {
    private var pending: Deque<Work?> = []
    private var head = 0
    private var isDraining: Bool

    package init(suspended: Bool = false) { isDraining = suspended }

    package var isIdle: Bool { pending.isEmpty && !isDraining }

    package mutating func append(_ work: Work) { pending.append(work) }

    package mutating func reserve() -> Int {
        defer { pending.append(nil) }
        return head &+ pending.count
    }

    package mutating func next(_ owns: inout Bool, completing arrival: (Int, Work)? = nil) -> Work? {
        switch arrival {
        case (let position, let work)?: pending[position &- head] = work
        case nil: break
        }
        switch pending.first {
        case .some(.some) where owns || !isDraining:
            (owns, isDraining) = (true, true)
            head &+= 1
            return pending.removeFirst()
        default:
            (owns, isDraining) = (false, isDraining && !owns)
            return nil
        }
    }
}
