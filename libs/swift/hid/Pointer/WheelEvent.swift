public import AppKit
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WheelEvent: Equatable, Sendable {
    public enum Unit: Equatable, Sendable {
        case points
        case lines
    }

    public enum CapturePhase: Equatable, Sendable {
        case gesture
        case handoff
        case momentum
    }

    @MemberwiseInit(.public) public struct Timing: Equatable, Sendable {
        public enum Edge: Equatable, Sendable {
            case began
            case changed
            case ended
            case cancelled
        }

        public enum Stage: Equatable, Sendable {
            case ignored
            case preview
            case impulse
            case gesture(Edge)
            case momentum(Edge)
        }

        public let direct: NSEvent.Phase
        public let timestamp: TimeInterval
        @Init(default: NSEvent.Phase()) public let momentum: NSEvent.Phase

        public var phase: NSEvent.Phase { isMomentum ? momentum : direct }
        public var isMomentum: Bool { !momentum.isEmpty }
        public var startsSequence: Bool { stage == .impulse || stage == .gesture(.began) }

        public var stage: Stage {
            let edges: [(phases: NSEvent.Phase, edge: Edge)] = [(.cancelled, .cancelled), (.ended, .ended), (.began, .began), ([.changed, .stationary], .changed)]
            let edge = edges.first { candidate in !phase.isDisjoint(with: candidate.phases) }?.edge
            return switch (edge, phase) {
            case (let edge?, _): isMomentum ? .momentum(edge) : .gesture(edge)
            case (nil, []): .impulse
            case (nil, .mayBegin) where !isMomentum: .preview
            case (nil, _): .ignored
            }
        }
    }

    public let delta: CGVector
    public let unit: Unit
    public let timing: Timing
    @Init(default: false) public let isDirectionInvertedFromDevice: Bool
    @Init(default: NSEvent.ModifierFlags()) public let modifiers: NSEvent.ModifierFlags
    @Init(default: CGPoint.zero) public let locationInWindow: CGPoint

    public init?(_ event: NSEvent) {
        switch event.type {
        case .scrollWheel:
            self.init(
                delta: CGVector(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY), unit: event.hasPreciseScrollingDeltas ? .points : .lines,
                timing: Timing(direct: event.phase, timestamp: event.timestamp, momentum: event.momentumPhase), isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                modifiers: event.modifierFlags, locationInWindow: event.locationInWindow)
        default: return nil
        }
    }

    public var hasMotion: Bool { delta.dx.isFinite && delta.dy.isFinite && delta != .zero }

    public func points(lineSize: CGSize) -> CGVector {
        switch unit {
        case .points: delta
        case .lines: CGVector(dx: delta.dx * lineSize.width, dy: delta.dy * lineSize.height)
        }
    }
}
