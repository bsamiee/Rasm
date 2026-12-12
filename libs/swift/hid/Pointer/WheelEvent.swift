public import AppKit
public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct WheelEvent: Equatable, Sendable {
    // --- [DELTA]

    public enum Unit: Equatable, Sendable {
        case points
        case lines
    }

    public let delta: CGVector
    public let unit: Unit
    public let isDirectionInvertedFromDevice: Bool

    public var hasMotion: Bool { delta.dx.isFinite && delta.dy.isFinite && (delta.dx != 0 || delta.dy != 0) }

    public func points(lineSize: CGSize) -> CGVector {
        switch unit {
        case .points: delta
        case .lines: CGVector(dx: delta.dx * lineSize.width, dy: delta.dy * lineSize.height)
        }
    }

    // --- [CONTEXT]

    public let timing: WheelTiming
    public let modifiers: NSEvent.ModifierFlags
    public let locationInWindow: CGPoint

    public init(delta: CGVector, unit: Unit, timing: WheelTiming, isDirectionInvertedFromDevice: Bool = false, modifiers: NSEvent.ModifierFlags = [], locationInWindow: CGPoint = .zero) {
        self.delta = delta
        self.unit = unit
        self.timing = timing
        self.isDirectionInvertedFromDevice = isDirectionInvertedFromDevice
        self.modifiers = modifiers
        self.locationInWindow = locationInWindow
    }

    public init?(_ event: NSEvent) {
        switch event.type {
        case .scrollWheel:
            self.init(
                delta: CGVector(dx: event.scrollingDeltaX, dy: event.scrollingDeltaY), unit: event.hasPreciseScrollingDeltas ? .points : .lines,
                timing: WheelTiming(direct: event.phase, momentum: event.momentumPhase, timestamp: event.timestamp), isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                modifiers: event.modifierFlags, locationInWindow: event.locationInWindow)
        default: return nil
        }
    }
}

public struct WheelTiming: Equatable, Sendable {
    // --- [PHASES]

    public let direct: NSEvent.Phase
    public let momentum: NSEvent.Phase
    public let timestamp: TimeInterval

    public init(direct: NSEvent.Phase, momentum: NSEvent.Phase = [], timestamp: TimeInterval) {
        self.direct = direct
        self.momentum = momentum
        self.timestamp = timestamp
    }

    public var phase: NSEvent.Phase { isMomentum ? momentum : direct }
    public var isMomentum: Bool { !momentum.isEmpty }
    public var startsSequence: Bool { stage == .impulse || stage == .begin }

    // --- [DELIVERY]

    package enum Stage {
        case ignored, preview, impulse, begin, update, release, cancel
        case momentumBegin, momentumUpdate, momentumEnd, momentumCancel
    }

    package var stage: Stage {
        let phase = phase
        return switch isMomentum {
        case true where phase.contains(.cancelled): .momentumCancel
        case true where phase.contains(.ended): .momentumEnd
        case true where phase.contains(.began): .momentumBegin
        case true where !phase.isDisjoint(with: [.changed, .stationary]): .momentumUpdate
        case false where phase.contains(.cancelled): .cancel
        case false where phase.contains(.ended): .release
        case false where phase.contains(.mayBegin): .preview
        case false where phase.isEmpty: .impulse
        case false where phase.contains(.began): .begin
        case false where !phase.isDisjoint(with: [.changed, .stationary]): .update
        case true, false: .ignored
        }
    }
}
