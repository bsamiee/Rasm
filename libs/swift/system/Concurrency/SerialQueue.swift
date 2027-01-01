private import DequeModule

// --- [TYPES] ---------------------------------------------------------------------------

public struct SerialQueue<Work: Sendable>: Sendable {
    private enum Slot: Sendable {
        case reserved
        case ready(Work)
        case skipped
    }

    private var pending: Deque<Slot> = []
    private var head = 0
    private var isDraining: Bool

    public init(suspended: Bool = false) { isDraining = suspended }

    public var isIdle: Bool { pending.isEmpty && !isDraining }

    public mutating func append(_ work: Work) { pending.append(.ready(work)) }

    mutating func begin(_ work: Work) -> Work? {
        switch pending.first {
        case nil where !isDraining:
            isDraining = true
            head &+= 1
            return .some(work)
        default:
            append(work)
            var owns = false
            return isDraining ? nil : next(&owns)
        }
    }

    public mutating func reserve() -> Int {
        defer { pending.append(.reserved) }
        return head &+ pending.count
    }

    public mutating func next(_ owns: inout Bool, skipping position: Int) -> Work? { next(&owns, resolving: (position, .skipped)) }

    public mutating func next(_ owns: inout Bool, completing arrival: (Int, Work)? = nil) -> Work? { next(&owns, resolving: arrival.map { position, work in (position, .ready(work)) }) }

    private mutating func next(_ owns: inout Bool, resolving arrival: (Int, Slot)?) -> Work? {
        switch arrival {
        case (let position, let slot)?:
            let index = position &- head
            switch pending.indices.contains(index) ? pending[index] : nil {
            case .reserved?: pending[index] = slot
            default: break
            }
        case nil: break
        }
        while case .skipped? = pending.first {
            pending.removeFirst()
            head &+= 1
        }
        switch pending.first {
        case .ready(let work)? where owns || !isDraining:
            pending.removeFirst()
            head &+= 1
            (owns, isDraining) = (true, true)
            return .some(work)
        default:
            (owns, isDraining) = (false, isDraining && !owns)
            return nil
        }
    }
}
