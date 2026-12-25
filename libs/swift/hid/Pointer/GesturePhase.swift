public import AppKit

// --- [TYPES] ---------------------------------------------------------------------------

public enum GesturePhase: Hashable, Sendable {
    case began
    case changed
    case ended
    case cancelled

    public init?(_ phase: NSEvent.Phase) {
        let phases: [(phases: NSEvent.Phase, phase: Self)] = [(.cancelled, .cancelled), (.ended, .ended), (.began, .began), ([.changed, .stationary], .changed)]
        switch phases.first(where: { candidate in !phase.isDisjoint(with: candidate.phases) }) {
        case let match?: self = match.phase
        case nil: return nil
        }
    }
}
