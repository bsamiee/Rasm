public import CoreGraphics
import Encoding

// --- [MODELS] --------------------------------------------------------------------------

public struct RadialMetrics: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let outerRadius: Double
    public let innerRadius: Double
    public let deadzoneRadius: Double
    public let cardinalBiasDegrees: Double
    public let swipeStepThreshold: Double
    public let magnifyStepThreshold: Double
    public let antiSpinCutoffDegrees: Double
    public let ringStepWidth: Double

    // --- [CONSTANTS]

    public static let standard = Self(
        outerRadius: 110,
        innerRadius: 34,
        deadzoneRadius: 18,
        cardinalBiasDegrees: 6,
        swipeStepThreshold: 40,
        magnifyStepThreshold: 0.15,
        antiSpinCutoffDegrees: 179,
        ringStepWidth: 44,
    )

    // --- [INITIALIZATION]

    public init(
        outerRadius: Double = 110,
        innerRadius: Double = 34,
        deadzoneRadius: Double = 18,
        cardinalBiasDegrees: Double = 6,
        swipeStepThreshold: Double = 40,
        magnifyStepThreshold: Double = 0.15,
        antiSpinCutoffDegrees: Double = 179,
        ringStepWidth: Double = 44,
    ) {
        self.outerRadius = max(1, outerRadius)
        self.innerRadius = max(0, innerRadius)
        self.deadzoneRadius = max(0, deadzoneRadius)
        self.cardinalBiasDegrees = max(0, cardinalBiasDegrees)
        self.swipeStepThreshold = max(1, swipeStepThreshold)
        self.magnifyStepThreshold = max(0.01, magnifyStepThreshold)
        self.antiSpinCutoffDegrees = min(max(90, antiSpinCutoffDegrees), 180)
        self.ringStepWidth = max(1, ringStepWidth)
    }
}

@TaggedEncodable
@TaggedDecodable
public enum RadialOutcome: Hashable, Sendable {
    case center
    case slot(index: Int, ring: Int)
    case resumeCurrent
    case cancelled
}

public struct RadialState: Hashable, Codable, Sendable {
    public let origin: CGPoint
    public let slotCount: Int
    public let lastAngleDegrees: Double?
    public let unwrappedAngleDegrees: Double
    public let currentSlot: Int?
    public let ringIndex: Int
    public let maxVisitedRing: Int
    public let cancelled: Bool

    public init(
        origin: CGPoint,
        slotCount: Int = 8,
        lastAngleDegrees: Double? = nil,
        unwrappedAngleDegrees: Double = 0,
        currentSlot: Int? = nil,
        ringIndex: Int = 0,
        maxVisitedRing: Int = 0,
        cancelled: Bool = false,
    ) {
        self.origin = origin
        self.slotCount = max(1, slotCount)
        self.lastAngleDegrees = lastAngleDegrees
        self.unwrappedAngleDegrees = unwrappedAngleDegrees
        self.currentSlot = currentSlot
        self.ringIndex = ringIndex
        self.maxVisitedRing = maxVisitedRing
        self.cancelled = cancelled
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RadialGeometry: Sendable {
    public static func clampedOrigin(_ requested: CGPoint, outerRadius: Double, in bounds: CGRect) -> CGPoint {
        let minX = min(bounds.midX, bounds.minX + outerRadius)
        let maxX = max(bounds.midX, bounds.maxX - outerRadius)
        let minY = min(bounds.midY, bounds.minY + outerRadius)
        let maxY = max(bounds.midY, bounds.maxY - outerRadius)
        return CGPoint(x: min(max(requested.x, minX), maxX), y: min(max(requested.y, minY), maxY))
    }

    public static func clockwiseDegrees(from origin: CGPoint, to pointer: CGPoint) -> Double {
        let dx = pointer.x - origin.x
        let dy = pointer.y - origin.y
        let radians = atan2(dx, -dy)
        let degrees = radians * (180 / .pi)
        return degrees < 0 ? degrees + 360 : degrees
    }

    public static func shortestAngleDelta(from previous: Double, to current: Double) -> Double {
        let raw = (current - previous).truncatingRemainder(dividingBy: 360)
        return switch raw {
            case let value where value > 180: value - 360
            case let value where value <= -180: value + 360
            default: raw
        }
    }

    public static func slotIndex(forAngleDegrees angle: Double, slotCount: Int, cardinalBiasDegrees: Double = 0) -> Int {
        let count = max(1, slotCount)
        let normalized = ((angle.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let sector = 360.0 / Double(count)
        guard cardinalBiasDegrees > 0, count.isMultiple(of: 4) else {
            let shifted = (normalized + sector / 2).truncatingRemainder(dividingBy: 360)
            return Int(floor(shifted / sector)) % count
        }
        let bias = min(cardinalBiasDegrees, sector * 0.4)
        let nearestCardinal = round(normalized / 90.0) * 90.0
        let distFromCardinal = abs(normalized - nearestCardinal)
        if distFromCardinal <= (sector / 2 + bias) {
            return (Int(round(normalized / 90.0)) * (count / 4)) % count
        }
        let shifted = (normalized + sector / 2).truncatingRemainder(dividingBy: 360)
        return Int(floor(shifted / sector)) % count
    }

    public static func step(
        _ state: RadialState,
        pointer: CGPoint,
        metrics: RadialMetrics = .standard,
    ) -> (state: RadialState, outcome: RadialOutcome) {
        let distance = hypot(pointer.x - state.origin.x, pointer.y - state.origin.y)
        guard distance >= metrics.deadzoneRadius else {
            let wasCommitted = state.maxVisitedRing > 0 || state.currentSlot != nil
            let nextState = RadialState(
                origin: state.origin,
                slotCount: state.slotCount,
                lastAngleDegrees: state.lastAngleDegrees,
                unwrappedAngleDegrees: state.unwrappedAngleDegrees,
                currentSlot: nil,
                ringIndex: 0,
                maxVisitedRing: state.maxVisitedRing,
                cancelled: wasCommitted,
            )
            return (nextState, wasCommitted ? .cancelled : .center)
        }

        let angle = clockwiseDegrees(from: state.origin, to: pointer)
        let delta = state.lastAngleDegrees.map { prev in shortestAngleDelta(from: prev, to: angle) } ?? 0
        let clampedDelta = abs(delta) >= metrics.antiSpinCutoffDegrees ? 0 : delta
        let nextUnwrapped = state.unwrappedAngleDegrees + clampedDelta
        let slot = slotIndex(forAngleDegrees: angle, slotCount: state.slotCount, cardinalBiasDegrees: metrics.cardinalBiasDegrees)

        let rawRing = max(0, Int(floor(max(0, distance - metrics.innerRadius) / metrics.ringStepWidth)))
        let inwardReversal = rawRing < state.maxVisitedRing
        let nextMaxRing = max(state.maxVisitedRing, rawRing)
        let originCrossed = state.currentSlot.map { prev in abs(prev - slot) == state.slotCount / 2 } ?? false

        let outcome: RadialOutcome =
            switch (state.cancelled && rawRing == 0, inwardReversal && !originCrossed) {
                case (true, _): .cancelled
                case (false, true): .resumeCurrent
                case (false, false): .slot(index: slot, ring: rawRing)
            }

        let nextState = RadialState(
            origin: state.origin,
            slotCount: state.slotCount,
            lastAngleDegrees: angle,
            unwrappedAngleDegrees: nextUnwrapped,
            currentSlot: slot,
            ringIndex: rawRing,
            maxVisitedRing: nextMaxRing,
            cancelled: outcome == .cancelled,
        )
        return (nextState, outcome)
    }

    public static func stepMultitouch(
        _ state: RadialState,
        delta: CGVector,
        magnification: Double = 0,
        metrics: RadialMetrics = .standard,
    ) -> RadialState {
        let nextRing: Int =
            switch magnification {
                case let delta where delta >= metrics.magnifyStepThreshold: state.ringIndex + 1
                case let delta where delta <= -metrics.magnifyStepThreshold: max(0, state.ringIndex - 1)
                default: state.ringIndex
            }
        let mag = hypot(delta.dx, delta.dy)
        guard mag >= metrics.swipeStepThreshold else {
            return RadialState(
                origin: state.origin,
                slotCount: state.slotCount,
                lastAngleDegrees: state.lastAngleDegrees,
                unwrappedAngleDegrees: state.unwrappedAngleDegrees,
                currentSlot: state.currentSlot,
                ringIndex: nextRing,
                maxVisitedRing: max(state.maxVisitedRing, nextRing),
                cancelled: state.cancelled,
            )
        }
        let targetPoint = CGPoint(x: state.origin.x + delta.dx, y: state.origin.y + delta.dy)
        let angle = clockwiseDegrees(from: state.origin, to: targetPoint)
        let slot = slotIndex(forAngleDegrees: angle, slotCount: state.slotCount, cardinalBiasDegrees: metrics.cardinalBiasDegrees)
        return RadialState(
            origin: state.origin,
            slotCount: state.slotCount,
            lastAngleDegrees: angle,
            unwrappedAngleDegrees: state.unwrappedAngleDegrees,
            currentSlot: slot,
            ringIndex: nextRing,
            maxVisitedRing: max(state.maxVisitedRing, nextRing),
            cancelled: false,
        )
    }
}
