public import AppKit
public import CoreGraphics

// --- [TYPES] ---------------------------------------------------------------------------

public enum GesturePhase: Hashable, Sendable {
    case began
    case changed
    case ended
    case cancelled

    public init?(_ phase: NSEvent.Phase) {
        switch phase {
        case _ where phase.contains(.cancelled): self = .cancelled
        case _ where phase.contains(.ended): self = .ended
        case _ where phase.contains(.began): self = .began
        case _ where !phase.isDisjoint(with: [.changed, .stationary]): self = .changed
        default: return nil
        }
    }

    public init?(gesture phase: CGGesturePhase) {
        switch phase {
        case .began: self = .began
        case .changed: self = .changed
        case .ended: self = .ended
        case .cancelled: self = .cancelled
        default: return nil
        }
    }
}
