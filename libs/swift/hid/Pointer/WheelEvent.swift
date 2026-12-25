public import AppKit
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct WheelEvent: Equatable, Sendable {
    public enum Unit: Equatable, Sendable {
        case points
        case lines
    }

    public let delta: CGVector
    public let unit: Unit
    public let timing: WheelTiming
    @Init(default: false) public let isDirectionInvertedFromDevice: Bool
    @Init(default: NSEvent.ModifierFlags()) public let modifiers: NSEvent.ModifierFlags
    @Init(default: CGPoint.zero) public let locationInWindow: CGPoint

    public init?(_ event: NSEvent) {
        switch event.type {
        case .scrollWheel:
            self.init(
                delta: CGVector(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY), unit: event.hasPreciseScrollingDeltas ? .points : .lines,
                timing: WheelTiming(direct: event.phase, timestamp: event.timestamp, momentum: event.momentumPhase), isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                modifiers: event.modifierFlags, locationInWindow: event.locationInWindow)
        default: return nil
        }
    }

    public var hasMotion: Bool { delta.dx.isFinite && delta.dy.isFinite && (delta.dx != 0 || delta.dy != 0) }

    public func points(lineSize: CGSize) -> CGVector {
        switch unit {
        case .points: delta
        case .lines: CGVector(dx: delta.dx * lineSize.width, dy: delta.dy * lineSize.height)
        }
    }
}

@MemberwiseInit(.public) public struct WheelTiming: Equatable, Sendable {
    package enum Stage {
        case ignored
        case preview
        case impulse
        case begin
        case update
        case release
        case cancel
        case momentumBegin
        case momentumUpdate
        case momentumEnd
        case momentumCancel
    }

    public let direct: NSEvent.Phase
    public let timestamp: TimeInterval
    @Init(default: NSEvent.Phase()) public let momentum: NSEvent.Phase

    public var phase: NSEvent.Phase { isMomentum ? momentum : direct }
    public var isMomentum: Bool { !momentum.isEmpty }
    public var startsSequence: Bool { stage == .impulse || stage == .begin }

    package var stage: Stage {
        switch phase {
        case let phase where phase.contains(.cancelled): isMomentum ? .momentumCancel : .cancel
        case let phase where phase.contains(.ended): isMomentum ? .momentumEnd : .release
        case []: .impulse
        case let phase where phase.contains(.began): isMomentum ? .momentumBegin : .begin
        case let phase where !phase.isDisjoint(with: [.changed, .stationary]): isMomentum ? .momentumUpdate : .update
        case let phase where !isMomentum && phase.contains(.mayBegin): .preview
        default: .ignored
        }
    }
}
