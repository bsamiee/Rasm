// --- [TYPES] ---------------------------------------------------------------------------

public enum CycleTransition: String, Codable, Sendable {
    case advance
    case reverse
    case selectCurrent
    case resumeCurrent
    case retainCurrent
    case restart
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CycleKey<WindowID: Hashable & Sendable, CycleID: Hashable & Sendable>: Hashable, Sendable {
    public let windowID: WindowID
    public let cycleID: CycleID

    public init(windowID: WindowID, cycleID: CycleID) { (self.windowID, self.cycleID) = (windowID, cycleID) }
}

extension CycleKey: Codable where WindowID: Codable, CycleID: Codable {}

public struct CycleProgressStore<WindowID: Hashable & Sendable, CycleID: Hashable & Sendable, Step: Hashable & Sendable, Origin: Hashable & Sendable>: Hashable, Sendable {
    // --- [TYPES]

    public struct Cursor: Hashable, Sendable {
        public let step: Step
        public let index: Int
        public let origin: Origin?

        public init(step: Step, index: Int, origin: Origin? = nil) { (self.step, self.index, self.origin) = (step, index, origin) }
    }

    // --- [PROPERTIES]

    public private(set) var cursors: [CycleKey<WindowID, CycleID>: Cursor]
    private var origins: [WindowID: Origin] = [:]

    public init(cursors: [CycleKey<WindowID, CycleID>: Cursor] = [:]) { self.cursors = cursors }

    // --- [OPERATIONS]

    public consuming func stepping(_ key: CycleKey<WindowID, CycleID>, through steps: [Step], transition: CycleTransition = .advance, origin: Origin? = nil) -> (store: Self, step: Step?) {
        let cursor = cursors[key]
        let current = cursor.flatMap { cursor in steps.indices.contains(cursor.index) && steps[cursor.index] == cursor.step ? cursor.index : steps.firstIndex(of: cursor.step) }
        let continuing = origin == nil || (origin == cursor?.origin && (origins[key.windowID] ?? origin) == origin) ? current : nil
        let index = steps.indices.last.map { (last: Int) -> Int in
            switch transition {
            case .restart: 0
            case .selectCurrent: continuing ?? 0
            case .resumeCurrent, .retainCurrent: current ?? 0
            case .advance: continuing.map { $0 == last ? 0 : $0 + 1 } ?? 0
            case .reverse: continuing.map { $0 == 0 ? last : $0 - 1 } ?? last
            }
        }
        switch transition {
        case .retainCurrent: break
        case .advance, .reverse, .selectCurrent, .resumeCurrent, .restart:
            cursors[key] = index.map { Cursor(step: steps[$0], index: $0, origin: origin ?? cursor?.origin) }
            origins[key.windowID] = index.flatMap { _ in origin } ?? origins[key.windowID]
        }
        return (self, index.map { steps[$0] })
    }

    public consuming func removing(_ window: WindowID) -> Self {
        cursors = cursors.filter { key, _ in key.windowID != window }
        origins[window] = nil
        return self
    }
}

extension CycleProgressStore.Cursor: Codable where Step: Codable, Origin: Codable {}
