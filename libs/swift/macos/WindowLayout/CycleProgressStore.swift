// --- [TYPES] ---------------------------------------------------------------------------

public enum CycleTransition: String, Hashable, Codable, Sendable {
    case advance
    case reverse
    case selectCurrent
    case resumeCurrent
    case restart
}

// --- [MODELS] --------------------------------------------------------------------------

public struct CycleKey<WindowID: Hashable & Sendable, CycleID: Hashable & Sendable>: Hashable, Sendable {
    public let windowID: WindowID
    public let cycleID: CycleID

    public init(windowID: WindowID, cycleID: CycleID) {
        self.windowID = windowID
        self.cycleID = cycleID
    }
}

extension CycleKey: Codable where WindowID: Codable, CycleID: Codable {}

public struct CycleCursor<ActionID: Hashable & Sendable>: Hashable, Sendable {
    public let childActionID: ActionID
    public let lastKnownIndex: Int
    public let sequenceOriginActionID: ActionID?

    public init(childActionID: ActionID, lastKnownIndex: Int, sequenceOriginActionID: ActionID? = nil) {
        self.childActionID = childActionID
        self.lastKnownIndex = lastKnownIndex
        self.sequenceOriginActionID = sequenceOriginActionID
    }
}

extension CycleCursor: Codable where ActionID: Codable {}

public struct CycleProgressStore<WindowID: Hashable & Sendable, CycleID: Hashable & Sendable, ActionID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public private(set) var cursors: [CycleKey<WindowID, CycleID>: CycleCursor<ActionID>]
    public let suppressScreenChangeCycle: Bool
    private var sequenceOrigins: [WindowID: ActionID] = [:]

    public init(
        cursors: [CycleKey<WindowID, CycleID>: CycleCursor<ActionID>] = [:],
        suppressScreenChangeCycle: Bool = true,
    ) {
        self.cursors = cursors
        self.suppressScreenChangeCycle = suppressScreenChangeCycle
    }

    // --- [OPERATIONS]

    public consuming func stepping(
        key: CycleKey<WindowID, CycleID>,
        actionIDs: [ActionID],
        transition: CycleTransition = .advance,
        sequenceOriginActionID: ActionID? = nil,
        triggeredFromScreenChange: Bool = false,
    ) -> (store: Self, selectedIndex: Int?, actionID: ActionID?) {
        guard !actionIDs.isEmpty else {
            cursors[key] = nil
            return (self, nil, nil)
        }
        let cursor = cursors[key]
        let currentIndex = cursor.flatMap { progress in
            actionIDs.indices.contains(progress.lastKnownIndex) && actionIDs[progress.lastKnownIndex] == progress.childActionID
                ? progress.lastKnownIndex
                : actionIDs.firstIndex(of: progress.childActionID)
        }
        guard !triggeredFromScreenChange || !suppressScreenChangeCycle else {
            let index = currentIndex ?? 0
            return (self, index, actionIDs[index])
        }

        let activeOrigin = sequenceOrigins[key.windowID]
        let sameSequence =
            sequenceOriginActionID == nil
            || (sequenceOriginActionID == cursor?.sequenceOriginActionID && (activeOrigin == nil || activeOrigin == sequenceOriginActionID))
        let sequenceIndex = sameSequence ? currentIndex : nil
        let nextIndex =
            switch transition {
                case .restart: 0
                case .selectCurrent: sequenceIndex ?? 0
                case .resumeCurrent: currentIndex ?? 0
                case .advance: sequenceIndex.map { ($0 + 1) % actionIDs.count } ?? 0
                case .reverse: sequenceIndex.map { ($0 - 1 + actionIDs.count) % actionIDs.count } ?? (actionIDs.count - 1)
            }
        let chosenID = actionIDs[nextIndex]
        cursors[key] = CycleCursor(
            childActionID: chosenID,
            lastKnownIndex: nextIndex,
            sequenceOriginActionID: sequenceOriginActionID ?? cursor?.sequenceOriginActionID,
        )
        sequenceOrigins[key.windowID] = sequenceOriginActionID ?? activeOrigin
        return (self, nextIndex, chosenID)
    }
}
