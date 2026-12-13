public import CoreGraphics
internal import Encoding

// --- [MODELS] --------------------------------------------------------------------------

public struct StashPolicy: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let maxPeekFraction: Double
    public let coexistenceGap: Double
    public let revealHysteresis: Double
    public let peekWidth: Double

    public static let standard = Self()

    // --- [INITIALIZATION]

    public init(maxPeekFraction: Double? = nil, coexistenceGap: Double? = nil, revealHysteresis: Double? = nil, peekWidth: Double? = nil) {
        self.maxPeekFraction = min(max(maxPeekFraction ?? 0.2, 0.01), 0.5)
        self.coexistenceGap = max(0, coexistenceGap ?? 100)
        self.revealHysteresis = max(0, revealHysteresis ?? 15)
        self.peekWidth = max(1, peekWidth ?? 24)
    }

    public init(from decoder: any Decoder) throws(DecodingError) {
        let fields = try DecodingError.converting(at: decoder.codingPath) { try decoder.container(keyedBy: CodingKeys.self) }
        try self.init(
            maxPeekFraction: fields.decodeField(forKey: .maxPeekFraction), coexistenceGap: fields.decodeField(forKey: .coexistenceGap),
            revealHysteresis: fields.decodeField(forKey: .revealHysteresis), peekWidth: fields.decodeField(forKey: .peekWidth))
    }
}

public struct StashEntry<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let windowID: WindowID
    public let edge: DisplayDirection
    public fileprivate(set) var restoredFrame: CGRect
    public fileprivate(set) var displayID: DisplayFrame.ID
    public let peekSize: Double
    public fileprivate(set) var isRevealed = false
}

extension StashEntry: Codable where WindowID: Codable {}

public struct StashLedger<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public package(set) var entries: [WindowID: StashEntry<WindowID>] = [:]

    public init() {}

    // --- [PARKING]

    public consuming func stashing(
        _ windowID: WindowID, edge: DisplayDirection, restoredFrame: CGRect, on display: DisplayFrame, peekSize: Double? = nil, policy: StashPolicy = .standard
    ) -> (ledger: Self, evicted: [WindowID: StashEntry<WindowID>]) {
        let incoming = DisplayFrame.clampedRect(restoredFrame, to: display.usableBounds)
        let evicted = entries.filter { id, entry in
            id != windowID && entry.displayID == display.id && entry.edge == edge
                && DisplayFrame.clampedRect(entry.restoredFrame, to: display.usableBounds).overlap(incoming, across: edge).shared > -policy.coexistenceGap
        }
        evicted.keys.forEach { id in entries[id] = nil }
        entries[windowID] = StashEntry(windowID: windowID, edge: edge, restoredFrame: restoredFrame, displayID: display.id, peekSize: peekSize ?? policy.peekWidth)
        return (self, evicted)
    }

    public consuming func unstashing(_ windowID: WindowID) -> (ledger: Self, restoredFrame: CGRect?) {
        let restored = entries.removeValue(forKey: windowID)?.restoredFrame
        return (self, restored)
    }

    public consuming func reanchoring(_ windowID: WindowID, to display: DisplayFrame, frame: CGRect) -> Self {
        entries[windowID]?.restoredFrame = frame
        entries[windowID]?.displayID = display.id
        return self
    }

    // --- [REVEAL]

    public consuming func settingRevealed(_ revealed: Bool, for windowID: WindowID) -> Self {
        entries[windowID]?.isRevealed = revealed
        return self
    }

    public consuming func updatingReveal(for windowID: WindowID, cursor: CGPoint, in bounds: CGRect, policy: StashPolicy = .standard) -> Self {
        let reach = entries[windowID]?.isRevealed == true ? policy.revealHysteresis : 0
        let hovered = stashedFrame(for: windowID, in: bounds, policy: policy)?.insetBy(dx: -reach, dy: -reach).contains(cursor) == true
        return settingRevealed(hovered, for: windowID)
    }

    // --- [GEOMETRY]

    public func stashedFrame(for windowID: WindowID, in bounds: CGRect, policy: StashPolicy = .standard) -> CGRect? {
        entries[windowID].map { (entry: StashEntry<WindowID>) -> CGRect in
            let extent = entry.restoredFrame.facing(entry.edge).width
            let peek = entry.isRevealed ? extent : min(max(1, entry.peekSize), bounds.facing(entry.edge).width * policy.maxPeekFraction, extent)
            return CGRect(origin: DisplayFrame.clampedRect(entry.restoredFrame, to: bounds).origin, size: entry.restoredFrame.size).parked(beyond: entry.edge, of: bounds, peek: peek)
        }
    }
}

extension StashLedger: Codable where WindowID: Codable {}
