public import AppKit
internal import CoreGraphics
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelSample: Equatable, Sendable {
    public let delta: CGFloat
    public let isPrecise: Bool
    public let isOnAxis: Bool
    public let startsSequence: Bool

    let timing: WheelEvent.Timing

    public init(delta: CGFloat, isPrecise: Bool, isOnAxis: Bool = true, phase: NSEvent.Phase = [], isMomentum: Bool = false, timestamp: Duration = .zero) {
        self.delta = delta
        self.isPrecise = isPrecise
        self.isOnAxis = isOnAxis
        timing = WheelEvent.Timing(direct: isMomentum ? [] : phase, timestamp: timestamp, momentum: isMomentum ? phase : [])
        startsSequence = timing.startsSequence
    }

    public init?(_ event: NSEvent, axis: Axis) {
        switch WheelEvent(event) {
        case let wheel?: self.init(wheel, axis: axis, startsSequence: wheel.timing.startsSequence)
        case nil: return nil
        }
    }

    init(_ wheel: WheelEvent, axis: Axis, startsSequence: Bool) {
        let (along, across) = axis.oriented(wheel.delta.dx, wheel.delta.dy)
        delta = along
        isPrecise = wheel.unit == .points
        isOnAxis = abs(along) >= abs(across)
        timing = wheel.timing
        self.startsSequence = startsSequence
    }

    public var phase: NSEvent.Phase { timing.phase }
    public var isMomentum: Bool { timing.isMomentum }
    public var timestamp: Duration { timing.timestamp }
}

public struct WheelSequence<Position: Equatable>: Equatable {
    private var capture: WheelCapture<Position?>?

    public static var idle: Self { Self() }
    public static var handoffDelay: Duration { WheelRoutingPolicy().momentumHandoff }

    public var pendingSnap: Self? { capture?.phase == .handoff ? self : nil }
    public var pendingPosition: Position? { capture?.owner }
    public var withoutPosition: Self { Self(capture: capture?.map { _ in nil }) }

    var isDirect: Bool { capture?.phase == .gesture }

    public func rejectingWrite(for sample: WheelSample, committed: Bool) -> Self {
        switch (sample.timing.stage, committed) {
        case (.impulse, false): self
        case (.gesture, false), (.momentum, false), (.preview, false), (.ignored, false): sample.startsSequence ? .idle : withoutPosition
        case (_, true): withoutPosition
        }
    }

    public func receiving(_ sample: WheelSample, position: Position, advance: (Position) -> Position?, finalize: (Position) -> Position) -> (sequence: Self, position: Position, consumed: Bool)? {
        let expired = capture?.isExpired(at: sample.timestamp) == true
        let ownsPosition = pendingPosition == position
        let current = expired && ownsPosition ? finalize(position) : position
        let held = ownsPosition ? capture : withoutPosition.capture
        let hasDelta = sample.delta.isFinite && sample.delta != 0
        let routed: (capture: WheelCapture<Position?>?, owner: Position??, startsSequence: Bool) = sample.timing.route(held) { _ in
            sample.isOnAxis && hasDelta ? advance(current).map(Optional.some) : nil
        }
        let next = Self(capture: routed.capture)

        switch (routed.startsSequence, routed.owner) {
        case (true, .some(let proposed?)) where sample.timing.stage == .impulse:
            let value = finalize(proposed)
            return value != current ? (next.withoutPosition, value, true) : next == self ? nil : (next, current, false)
        case (true, .some(let proposed?)): return (next, proposed, true)
        case (false, .some):
            let value = ownsPosition && hasDelta && !sample.phase.contains(.cancelled) ? advance(current) ?? current : current
            let continued: WheelCapture<Position?>? = routed.capture?.map { _ in ownsPosition ? value : nil }
            let settled: Position = ownsPosition && continued == nil ? finalize(value) : value
            return (Self(capture: continued), settled, true)
        case (true, .some(nil)), (_, nil): return next == self ? nil : (next, current, false)
        }
    }

    func accumulating(_ sample: WheelSample, from position: CGFloat? = nil, sign: CGFloat = 1) -> (sequence: Self, position: CGFloat, consumed: Bool)? where Position == CGFloat {
        let interrupted = sample.timing.stage == .impulse && pendingPosition != nil && capture?.isExpired(at: sample.timestamp) != true
        return interrupted ? nil : receiving(sample, position: position ?? pendingPosition ?? 0, advance: { (sample.startsSequence ? 0 : $0) + sample.delta * sign }, finalize: { $0 })
    }
}

extension WheelSequence: Sendable where Position: Sendable {}

public struct PixelStepAccumulator: Equatable, Sendable {
    public let stepSize: CGFloat
    public private(set) var remainder: CGFloat = 0

    public init?(stepSize: CGFloat) {
        switch stepSize.positiveFinite {
        case let size?: self.stepSize = size
        case nil: return nil
        }
    }

    public mutating func accumulate(_ delta: CGFloat) -> Int {
        let moves = delta.isFinite && delta != 0
        let total = (delta.sign == remainder.sign ? remainder : 0) + delta
        let steps = (total / stepSize).rounded(.towardZero)
        remainder = moves ? (total.isFinite ? total : delta).truncatingRemainder(dividingBy: stepSize) : remainder
        return moves ? Int(exactly: steps) ?? (steps < 0 ? .min : .max) : 0
    }

    public mutating func reset() { remainder = 0 }
}
