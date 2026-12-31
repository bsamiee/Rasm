internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public enum CycleTransition: String, Codable, Sendable {
    case advance
    case reverse
    case selectCurrent
    case resumeCurrent
    case retainCurrent
    case restart
}

@MemberwiseInit(.public) public struct CycleProgress<CycleID: Hashable & Sendable, Step: Hashable & Sendable, Origin: Hashable & Sendable>: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Cursor: Hashable, Sendable {
        public let step: Step
        public let index: Int
        @Init(default: nil) public let origin: Origin?
    }

    @Init(.public) public private(set) var cursors: [CycleID: Cursor] = [:]
    @Init(.ignore) private var latestOrigin: Origin? = nil

    public consuming func stepping(_ id: CycleID, through steps: [Step], transition: CycleTransition = .advance, origin: Origin? = nil, restartIndex: Int = 0) -> (progress: Self, step: Step?) {
        let cursor = cursors[id]
        let current = transition == .restart ? nil : cursor.flatMap { cursor in steps.element(at: cursor.index) == cursor.step ? cursor.index : steps.firstIndex(of: cursor.step) }
        let continuing = origin == nil || (origin == cursor?.origin && (latestOrigin ?? origin) == origin) ? current : nil
        let index: Int =
            switch transition {
            case .restart: max(0, restartIndex) % max(1, steps.count)
            case .selectCurrent: continuing ?? 0
            case .resumeCurrent, .retainCurrent: current ?? 0
            case .advance: continuing.map { index in (index + 1) % steps.count } ?? 0
            case .reverse: ((continuing ?? 0) + steps.count - 1) % max(1, steps.count)
            }
        let next = steps.element(at: index).map { step in Cursor(step: step, index: index, origin: origin ?? cursor?.origin) }
        switch transition {
        case .retainCurrent: return (self, next?.step)
        case .advance, .reverse, .selectCurrent, .resumeCurrent, .restart:
            cursors[id] = next
            latestOrigin = next.flatMap { _ in origin } ?? latestOrigin
            return (self, next?.step)
        }
    }
}

extension CycleProgress.Cursor: Codable where Step: Codable, Origin: Codable {}
