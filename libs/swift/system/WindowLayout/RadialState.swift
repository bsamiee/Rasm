public import CoreGraphics
internal import Encoding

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
    private let commitRadiusOverride: Double?
    private let cancelRadiusOverride: Double?
    private let originCrossingDegreesOverride: Double?

    // --- [CONSTANTS]

    public static let standard = Self()

    // --- [QUERIES]

    public var commitRadius: Double { max(0, commitRadiusOverride ?? max(innerRadius, deadzoneRadius)) }
    public var cancelRadius: Double { min(commitRadius, max(0, cancelRadiusOverride ?? deadzoneRadius)) }
    public var originCrossingDegrees: Double { min(max(90, originCrossingDegreesOverride ?? 150), 180) }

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
        commitRadius: Double? = nil,
        cancelRadius: Double? = nil,
        originCrossingDegrees: Double? = nil,
    ) {
        self.outerRadius = max(1, outerRadius)
        self.innerRadius = max(0, innerRadius)
        self.deadzoneRadius = max(0, deadzoneRadius)
        self.cardinalBiasDegrees = max(0, cardinalBiasDegrees)
        self.swipeStepThreshold = max(1, swipeStepThreshold)
        self.magnifyStepThreshold = max(0.01, magnifyStepThreshold)
        self.antiSpinCutoffDegrees = min(max(90, antiSpinCutoffDegrees), 180)
        self.ringStepWidth = max(1, ringStepWidth)
        commitRadiusOverride = commitRadius
        cancelRadiusOverride = cancelRadius
        originCrossingDegreesOverride = originCrossingDegrees
    }

    // --- [CODING]

    private enum CodingKeys: String, CodingKey {
        case outerRadius, innerRadius, deadzoneRadius, cardinalBiasDegrees
        case swipeStepThreshold, magnifyStepThreshold, antiSpinCutoffDegrees, ringStepWidth
        case commitRadiusOverride = "commitRadius"
        case cancelRadiusOverride = "cancelRadius"
        case originCrossingDegreesOverride = "originCrossingDegrees"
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
    // --- [PROPERTIES]

    public let origin: CGPoint
    public let slotCount: Int
    public let lastAngleDegrees: Double?
    public let unwrappedAngleDegrees: Double
    public let currentSlot: Int?
    public let ringIndex: Int
    public let maxVisitedRing: Int
    public let cancelled: Bool
    fileprivate let physicalPointer: CGPoint?
    private let displacement: CGVector?

    // --- [QUERIES]

    public var accumulatedDelta: CGVector { displacement ?? .zero }
    public var virtualPointer: CGPoint {
        CGPoint(x: origin.x + accumulatedDelta.dx, y: origin.y + accumulatedDelta.dy)
    }

    // --- [INITIALIZATION]

    public init(
        origin: CGPoint,
        slotCount: Int = 8,
        lastAngleDegrees: Double? = nil,
        unwrappedAngleDegrees: Double = 0,
        currentSlot: Int? = nil,
        ringIndex: Int = 0,
        maxVisitedRing: Int = 0,
        cancelled: Bool = false,
        pointer: CGPoint? = nil,
        accumulatedDelta: CGVector? = nil,
    ) {
        self.origin = origin
        self.slotCount = max(1, slotCount)
        self.lastAngleDegrees = lastAngleDegrees
        self.unwrappedAngleDegrees = unwrappedAngleDegrees
        self.currentSlot = currentSlot
        self.ringIndex = ringIndex
        self.maxVisitedRing = maxVisitedRing
        self.cancelled = cancelled
        physicalPointer = pointer
        displacement = accumulatedDelta
    }

    // --- [CODING]

    private enum CodingKeys: String, CodingKey {
        case origin, slotCount, lastAngleDegrees, unwrappedAngleDegrees, currentSlot
        case ringIndex, maxVisitedRing, cancelled, physicalPointer
        case displacement = "accumulatedDelta"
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
        let difference = (current - previous).truncatingRemainder(dividingBy: 360)
        return switch difference {
            case let value where value > 180: value - 360
            case let value where value <= -180: value + 360
            default: difference
        }
    }

    public static func slotIndex(forAngleDegrees angle: Double, slotCount: Int, cardinalBiasDegrees: Double = 0) -> Int {
        let count = max(1, slotCount)
        let normalized = ((angle.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360)
        let sector = 360.0 / Double(count)
        let bias = min(cardinalBiasDegrees, sector * 0.4)
        let nearestCardinal = round(normalized / 90.0) * 90.0
        let distFromCardinal = abs(normalized - nearestCardinal)
        let shifted = (normalized + sector / 2).truncatingRemainder(dividingBy: 360)
        return cardinalBiasDegrees > 0 && count.isMultiple(of: 4) && distFromCardinal <= sector / 2 + bias
            ? (Int(round(normalized / 90.0)) * (count / 4)) % count
            : Int(floor(shifted / sector)) % count
    }

    public static func step(
        _ state: RadialState,
        pointer: CGPoint,
        movement: CGVector? = nil,
        metrics: RadialMetrics = .standard,
    ) -> (state: RadialState, outcome: RadialOutcome) {
        let previousPointer = state.physicalPointer ?? state.origin
        let deltaPointer = movement ?? CGVector(dx: pointer.x - previousPointer.x, dy: pointer.y - previousPointer.y)
        let displacement = CGVector(
            dx: state.accumulatedDelta.dx + deltaPointer.dx,
            dy: state.accumulatedDelta.dy + deltaPointer.dy,
        )
        let virtualPointer = CGPoint(x: state.origin.x + displacement.dx, y: state.origin.y + displacement.dy)
        let distance = Double(hypot(displacement.dx, displacement.dy))
        let angle = clockwiseDegrees(from: state.origin, to: virtualPointer)
        let delta = state.lastAngleDegrees.map { prev in shortestAngleDelta(from: prev, to: angle) } ?? 0
        let clampedDelta = distance < metrics.commitRadius || abs(delta) >= metrics.antiSpinCutoffDegrees ? 0 : delta
        let nextUnwrapped = state.unwrappedAngleDegrees + clampedDelta
        let slot = slotIndex(forAngleDegrees: angle, slotCount: state.slotCount, cardinalBiasDegrees: metrics.cardinalBiasDegrees)
        let ring = max(0, Int(floor(max(0, distance - metrics.innerRadius) / metrics.ringStepWidth)))
        let originCrossed = abs(delta) >= metrics.originCrossingDegrees

        let outcome: RadialOutcome =
            switch (distance, state.currentSlot, state.cancelled) {
                case (..<metrics.cancelRadius, _, true), (..<metrics.cancelRadius, _?, false):
                    .cancelled
                case (..<metrics.commitRadius, _, true):
                    .cancelled
                case (..<metrics.commitRadius, nil, false):
                    .center
                case (..<metrics.commitRadius, _?, false):
                    .resumeCurrent
                case (_, _?, false) where ring < state.maxVisitedRing && !originCrossed:
                    .resumeCurrent
                case (_, _, _):
                    .slot(index: slot, ring: ring)
            }
        let selection: (slot: Int?, ring: Int, maxRing: Int) =
            switch outcome {
                case .center, .cancelled: (nil, 0, state.maxVisitedRing)
                case .resumeCurrent: (state.currentSlot, state.ringIndex, state.maxVisitedRing)
                case .slot(let index, let selectedRing):
                    (index, selectedRing, originCrossed || state.cancelled ? selectedRing : max(state.maxVisitedRing, selectedRing))
            }
        let nextState = RadialState(
            origin: state.origin,
            slotCount: state.slotCount,
            lastAngleDegrees: distance < metrics.commitRadius ? state.lastAngleDegrees : angle,
            unwrappedAngleDegrees: nextUnwrapped,
            currentSlot: selection.slot,
            ringIndex: selection.ring,
            maxVisitedRing: selection.maxRing,
            cancelled: outcome == .cancelled,
            pointer: pointer,
            accumulatedDelta: displacement,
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
        let moved = hypot(delta.dx, delta.dy) >= metrics.swipeStepThreshold
        let angle =
            moved
            ? clockwiseDegrees(from: state.origin, to: CGPoint(x: state.origin.x + delta.dx, y: state.origin.y + delta.dy))
            : nil
        let slot = angle.map { slotIndex(forAngleDegrees: $0, slotCount: state.slotCount, cardinalBiasDegrees: metrics.cardinalBiasDegrees) }
        return RadialState(
            origin: state.origin,
            slotCount: state.slotCount,
            lastAngleDegrees: angle ?? state.lastAngleDegrees,
            unwrappedAngleDegrees: state.unwrappedAngleDegrees,
            currentSlot: slot ?? state.currentSlot,
            ringIndex: nextRing,
            maxVisitedRing: max(state.maxVisitedRing, nextRing),
            cancelled: state.cancelled && !moved,
            pointer: state.physicalPointer,
            accumulatedDelta: moved ? delta : state.accumulatedDelta,
        )
    }
}
