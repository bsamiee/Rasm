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
    public let edge: DisplayDirection
    public var restoredFrame: CGRect
    public var displayID: Display.ID
    public var peekWidth: Double? = nil
    public var isRevealed: Bool = false

    public func frame(in bounds: CGRect, policy: StashPolicy = StashPolicy()) -> CGRect {
        let extent = restoredFrame.facing(edge).width
        let peek = isRevealed ? extent : min(extent, max(1, min(peekWidth ?? policy.peekWidth, bounds.facing(edge).width * policy.maxPeekFraction)))
        return CGRect(origin: restoredFrame.clamped(to: bounds).origin, size: restoredFrame.size).parked(beyond: edge, of: bounds, peek: peek)
    }

    public func isHovered(at cursor: CGPoint, in bounds: CGRect, policy: StashPolicy = StashPolicy()) -> Bool {
        let reach = isRevealed ? policy.revealHysteresis : 0
        return frame(in: bounds, policy: policy).insetBy(dx: -reach, dy: -reach).contains(cursor)
    }
}

extension StashedWindow: Codable where WindowID: Codable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IdentifiedArray {
    @discardableResult public mutating func stash(_ window: StashedWindow<ID>, in bounds: CGRect, policy: StashPolicy = StashPolicy()) -> Self where Element == StashedWindow<ID>, ID: Sendable {
        let incoming = window.restoredFrame.clamped(to: bounds)
        let evicted = filter { other in
            other.id != window.id && other.displayID == window.displayID && other.edge == window.edge
                && other.restoredFrame.clamped(to: bounds).overlap(incoming, across: window.edge).shared > -policy.coexistenceGap
        }
        removeAll { other in evicted.ids.contains(other.id) }
        updateOrAppend(window)
        return evicted
    }
}
