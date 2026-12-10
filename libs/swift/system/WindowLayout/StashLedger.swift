public import CoreGraphics

// --- [MODELS] --------------------------------------------------------------------------

public struct StashPolicy: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let maxPeekFraction: Double
    public let coexistenceGap: Double
    public let revealHysteresis: Double
    public let peekWidth: Double

    public static let standard = Self()

    public init(
        maxPeekFraction: Double = 0.2,
        coexistenceGap: Double = 100,
        revealHysteresis: Double = 15,
        peekWidth: Double = 24,
    ) {
        self.maxPeekFraction = min(max(0.01, maxPeekFraction), 0.5)
        self.coexistenceGap = max(0, coexistenceGap)
        self.revealHysteresis = max(0, revealHysteresis)
        self.peekWidth = max(1, peekWidth)
    }

    public var hideHysteresis: Double { revealHysteresis }

    // --- [CODING]

    private enum CodingKeys: String, CodingKey {
        case maxPeekFraction
        case coexistenceGap = "minCoexistenceGap"
        case revealHysteresis = "hideHysteresis"
        case peekWidth
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            maxPeekFraction: try container.decode(Double.self, forKey: .maxPeekFraction),
            coexistenceGap: try container.decode(Double.self, forKey: .coexistenceGap),
            revealHysteresis: try container.decode(Double.self, forKey: .revealHysteresis),
            peekWidth: try container.decodeIfPresent(Double.self, forKey: .peekWidth) ?? Self.standard.peekWidth,
        )
    }
}

public struct StashEntry<WindowID: Hashable & Sendable>: Hashable, Sendable {
    public let windowID: WindowID
    public let edge: LayoutEdge
    public fileprivate(set) var restoredFrame: CGRect
    public fileprivate(set) var displayID: DisplayID
    public let peekSize: Double
    public fileprivate(set) var isRevealed: Bool

    public init(
        windowID: WindowID,
        edge: LayoutEdge,
        restoredFrame: CGRect,
        displayID: DisplayID,
        peekSize: Double = StashPolicy.standard.peekWidth,
        isRevealed: Bool = false,
    ) {
        self.windowID = windowID
        self.edge = edge
        self.restoredFrame = restoredFrame
        self.displayID = displayID
        self.peekSize = peekSize
        self.isRevealed = isRevealed
    }
}

extension StashEntry: Codable where WindowID: Codable {}

public struct StashLedger<WindowID: Hashable & Sendable>: Hashable, Sendable {
    // --- [PROPERTIES]

    public private(set) var entries: [WindowID: StashEntry<WindowID>]
    public private(set) var persistedCommands: [WindowID: WindowCommand]

    public init(entries: [WindowID: StashEntry<WindowID>] = [:], persistedCommands: [WindowID: WindowCommand] = [:]) {
        self.entries = entries
        self.persistedCommands = persistedCommands
    }

    // --- [PARKING]

    public consuming func stashing(
        _ windowID: WindowID,
        edge: LayoutEdge,
        restoredFrame: CGRect,
        on display: DisplayFrame,
        peekSize: Double? = nil,
        lastCommand: WindowCommand? = nil,
        policy: StashPolicy = .standard,
    ) -> Self {
        stashingWithEvictions(windowID, edge: edge, restoredFrame: restoredFrame, on: display, peekSize: peekSize, lastCommand: lastCommand, policy: policy).ledger
    }

    public consuming func stashingWithEvictions(
        _ windowID: WindowID,
        edge: LayoutEdge,
        restoredFrame: CGRect,
        on display: DisplayFrame,
        peekSize: Double? = nil,
        lastCommand: WindowCommand? = nil,
        policy: StashPolicy = .standard,
    ) -> (ledger: Self, evicted: [WindowID: StashEntry<WindowID>]) {
        let incoming = Self.anchoredFrame(restoredFrame, in: display.usableBounds)
        let evicted = entries.filter { key, entry in
            guard key != windowID, entry.displayID == display.id, entry.edge == edge else { return false }
            let existing = Self.anchoredFrame(entry.restoredFrame, in: display.usableBounds)
            let separation =
                switch edge.axis {
                    case .horizontal:
                        max(existing.minY, incoming.minY) - min(existing.maxY, incoming.maxY)
                    case .vertical:
                        max(existing.minX, incoming.minX) - min(existing.maxX, incoming.maxX)
                }
            return separation < policy.coexistenceGap
        }
        for id in evicted.keys { entries[id] = nil }
        entries[windowID] = StashEntry(
            windowID: windowID,
            edge: edge,
            restoredFrame: restoredFrame,
            displayID: display.id,
            peekSize: peekSize ?? policy.peekWidth,
        )
        persistedCommands[windowID] = lastCommand ?? persistedCommands[windowID]
        return (self, evicted)
    }

    public consuming func unstashing(_ windowID: WindowID) -> (ledger: Self, restoredFrame: CGRect?) {
        let restored = entries.removeValue(forKey: windowID)?.restoredFrame
        return (self, restored)
    }

    public consuming func reanchoring(_ windowID: WindowID, to display: DisplayFrame, frame: CGRect) -> Self {
        guard var entry = entries[windowID] else { return self }
        entry.restoredFrame = frame
        entry.displayID = display.id
        entries[windowID] = entry
        return self
    }

    // --- [GEOMETRY]

    public func stashedFrame(
        for windowID: WindowID,
        in bounds: CGRect,
        policy: StashPolicy = .standard,
    ) -> CGRect? {
        guard let entry = entries[windowID] else { return nil }
        let size = entry.restoredFrame.size
        let (axisDim, windowDim) =
            switch entry.edge.axis {
                case .horizontal: (bounds.width, size.width)
                case .vertical: (bounds.height, size.height)
            }
        let peek = min(max(1, entry.peekSize), axisDim * policy.maxPeekFraction, windowDim)
        let anchored = Self.anchoredFrame(entry.restoredFrame, in: bounds)
        let (x, y): (Double, Double) =
            switch (entry.isRevealed, entry.edge) {
                case (true, .minX): (bounds.minX, anchored.minY)
                case (true, .maxX): (bounds.maxX - size.width, anchored.minY)
                case (true, .minY): (anchored.minX, bounds.minY)
                case (true, .maxY): (anchored.minX, bounds.maxY - size.height)
                case (false, .minX): (bounds.minX - size.width + peek, anchored.minY)
                case (false, .maxX): (bounds.maxX - peek, anchored.minY)
                case (false, .minY): (anchored.minX, bounds.minY - size.height + peek)
                case (false, .maxY): (anchored.minX, bounds.maxY - peek)
            }
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private static func anchoredFrame(_ frame: CGRect, in bounds: CGRect) -> CGRect {
        CGRect(
            x: max(bounds.minX, min(frame.minX, bounds.maxX - frame.width)),
            y: max(bounds.minY, min(frame.minY, bounds.maxY - frame.height)),
            width: frame.width,
            height: frame.height,
        )
    }

    // --- [REVEAL]

    public consuming func settingRevealed(_ revealed: Bool, for windowID: WindowID) -> Self {
        entries[windowID]?.isRevealed = revealed
        return self
    }

    public consuming func updatingReveal(for windowID: WindowID, cursor: CGPoint, in bounds: CGRect, policy: StashPolicy = .standard) -> Self {
        guard let entry = entries[windowID], let stashed = stashedFrame(for: windowID, in: bounds, policy: policy) else { return self }
        let triggerRect = entry.isRevealed ? stashed.insetBy(dx: -policy.revealHysteresis, dy: -policy.revealHysteresis) : stashed
        return settingRevealed(triggerRect.contains(cursor), for: windowID)
    }

    // --- [COMMANDS]

    public func persistedCommand(for windowID: WindowID) -> WindowCommand? {
        persistedCommands[windowID]
    }

    public consuming func clearingPersistedCommand(for windowID: WindowID) -> Self {
        persistedCommands[windowID] = nil
        return self
    }
}

extension StashLedger: Codable where WindowID: Codable {}
