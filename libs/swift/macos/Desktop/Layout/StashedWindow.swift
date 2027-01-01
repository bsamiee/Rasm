public import CoreGraphics
internal import Encoding
public import IdentifiedCollections
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct StashPolicy: Hashable, Sendable {
    public var maxPeekFraction: Double = 0.2
    public var coexistenceGap: Double = 100
    public var revealHysteresis: Double = 15
    public var peekWidth: Double = 24
}

@MemberwiseInit(.public) public struct StashedWindow<WindowID: Hashable & Sendable>: Hashable, Identifiable, Sendable {
    public let id: WindowID
    @Init(.public) public private(set) var edge: Direction
    public var restoredFrame: CGRect
    public var displayID: Display.ID
    public var peekWidth: Double? = nil
    public var isRevealed: Bool = false

    public consuming func avoiding(_ others: [CGRect], in bounds: CGRect, policy: StashPolicy = StashPolicy()) -> Self {
        edge = placement(in: bounds, policy: policy, revealed: false, avoiding: others).edge
        return self
    }

    public func frame(in bounds: CGRect, policy: StashPolicy = StashPolicy()) -> CGRect { placement(in: bounds, policy: policy, revealed: isRevealed, avoiding: []).frame }

    public func isHovered(at cursor: CGPoint, in bounds: CGRect, policy: StashPolicy = StashPolicy()) -> Bool {
        let reach = isRevealed && policy.revealHysteresis.isFinite ? max(0, policy.revealHysteresis) : 0
        return frame(in: bounds, policy: policy).insetBy(dx: -reach, dy: -reach).contains(cursor)
    }

    private func placement(in bounds: CGRect, policy: StashPolicy, revealed: Bool, avoiding others: [CGRect]) -> (edge: Direction, frame: CGRect) {
        let rect = CGRect(origin: restoredFrame.clamped(to: bounds).origin, size: restoredFrame.size)
        return rect.placement(beyond: edge, of: bounds, avoiding: others) { side in
            let length = side.axis.length
            let extent = abs(restoredFrame.size[keyPath: length])
            return revealed ? extent : min(extent, max(1, min(peekWidth ?? policy.peekWidth, abs(bounds.size[keyPath: length]) * policy.maxPeekFraction)))
        }
    }
}

extension StashedWindow: Codable where WindowID: Codable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IdentifiedArray {
    @discardableResult public mutating func stash(_ window: StashedWindow<ID>, in bounds: CGRect, policy: StashPolicy = StashPolicy()) -> Self where Element == StashedWindow<ID>, ID: Sendable {
        let incoming = window.restoredFrame.clamped(to: bounds).facing(window.edge)
        let gap = policy.coexistenceGap.isFinite ? Swift.max(0, policy.coexistenceGap) : 0
        let evicted = filter { other in
            other.id != window.id && other.displayID == window.displayID && other.edge == window.edge
                && other.restoredFrame.clamped(to: bounds).facing(window.edge).verticalOverlap(with: incoming).shared > -gap
        }
        switch evicted.count {
        case 0: break
        case 1: remove(id: evicted[0].id)
        default: removeAll { other in evicted.ids.contains(other.id) }
        }
        updateOrAppend(window)
        return evicted
    }
}
