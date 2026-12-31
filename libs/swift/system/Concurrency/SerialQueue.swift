private import DequeModule

// --- [TYPES] ---------------------------------------------------------------------------

package struct SerialQueue<Work: Sendable>: Sendable {
    private var pending: Deque<Work> = []
    private var isDraining: Bool

    package init(suspended: Bool = false) { isDraining = suspended }

    package mutating func append(_ work: Work) { pending.append(work) }

    package mutating func next(_ owns: inout Bool) -> Work? {
        owns = owns || !isDraining
        let work = owns ? pending.popFirst() : nil
        isDraining = owns ? work != nil : isDraining
        return work
    }
}
