public import CoreGraphics
internal import Encoding
public import IdentifiedCollections
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct EdgeHidePolicy: Hashable, Sendable {
    public var maximumExposedFraction: Double = 0.2
    public var coexistenceGap: Double = 100
    public var revealHysteresis: PaddingInsets = .uniform(15)
    public var exposedExtent: Double = 24
    public var edgeExtents: PaddingInsets? = nil
}

@MemberwiseInit(.public) public struct EdgeHiddenWindow<WindowID: Hashable & Sendable>: Hashable, Identifiable, Sendable {
    public let id: WindowID
    @Init(.public) public private(set) var edge: Direction
    public var restoredFrame: CGRect
    public var displayID: Display.ID
    public var exposedExtent: Double? = nil
    public var isRevealed: Bool = false

    public consuming func avoiding(_ others: [CGRect], in bounds: CGRect, policy: EdgeHidePolicy = EdgeHidePolicy()) -> Self {
        edge = placement(in: bounds, policy: policy, isShown: false, avoiding: others).edge
        return self
    }

    public func frame(in bounds: CGRect, policy: EdgeHidePolicy = EdgeHidePolicy()) -> CGRect { placement(in: bounds, policy: policy, isShown: isRevealed).frame }

    public func isHovered(at cursor: CGPoint, in bounds: CGRect, policy: EdgeHidePolicy = EdgeHidePolicy()) -> Bool {
        let frame = frame(in: bounds, policy: policy)
        let reach = isRevealed ? policy.revealHysteresis : .zero
        return Direction.allCases.allSatisfy { side in side.distance(from: cursor, to: frame) >= -max(0, reach[side]) }
    }

    private func placement(in bounds: CGRect, policy: EdgeHidePolicy, isShown: Bool, avoiding others: [CGRect] = []) -> (edge: Direction, frame: CGRect) {
        CGRect(origin: restoredFrame.clamped(to: bounds).origin, size: restoredFrame.size).placement(beyond: edge, of: bounds, avoiding: others) { side in
            let (whole, limit) = (abs(restoredFrame.size[keyPath: side.axis.length]), abs(bounds.size[keyPath: side.axis.length]) * policy.maximumExposedFraction)
            return isShown ? whole : min(whole, max(1, min(exposedExtent ?? policy.edgeExtents?[side] ?? policy.exposedExtent, limit)))
        }
    }
}

extension EdgeHiddenWindow: Codable where WindowID: Codable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IdentifiedArray {
    @discardableResult public mutating func hide(_ window: EdgeHiddenWindow<ID>, in bounds: CGRect, policy: EdgeHidePolicy = EdgeHidePolicy()) -> Self
    where Element == EdgeHiddenWindow<ID>, ID: Sendable {
        let incoming = window.restoredFrame.clamped(to: bounds).facing(window.edge)
        let gap = policy.coexistenceGap.isFinite ? Swift.max(0, policy.coexistenceGap) : 0
        let evicted = filter { other in
            other.id != window.id && other.displayID == window.displayID && other.edge == window.edge
                && other.restoredFrame.clamped(to: bounds).facing(window.edge).verticalOverlap(with: incoming).shared > -gap
        }
        removeAll { other in evicted[id: other.id] != nil }
        updateOrAppend(window)
        return evicted
    }
}
