public import CoreGraphics
internal import Errors

// --- [MODELS] --------------------------------------------------------------------------

public struct RadialMetrics: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let outerRadius: Double
    public let innerRadius: Double
    public let deadzoneRadius: Double
    public let commitRadius: Double
    public let cancelRadius: Double
    public let ringStepWidth: Double
    public let cardinalBiasDegrees: Double
    public let antiSpinCutoffDegrees: Double
    public let originCrossingDegrees: Double
    public let swipeStepThreshold: Double

    public static let standard = Self()

    // --- [INITIALIZATION]

    public init(
        outerRadius: Double? = nil, innerRadius: Double? = nil, deadzoneRadius: Double? = nil, commitRadius: Double? = nil, cancelRadius: Double? = nil, ringStepWidth: Double? = nil,
        cardinalBiasDegrees: Double? = nil, antiSpinCutoffDegrees: Double? = nil, originCrossingDegrees: Double? = nil, swipeStepThreshold: Double? = nil
    ) {
        self.outerRadius = max(1, outerRadius ?? 110)
        self.innerRadius = max(0, innerRadius ?? 34)
        self.deadzoneRadius = max(0, deadzoneRadius ?? 18)
        self.commitRadius = max(0, commitRadius ?? max(self.innerRadius, self.deadzoneRadius))
        self.cancelRadius = min(self.commitRadius, max(0, cancelRadius ?? self.deadzoneRadius))
        self.ringStepWidth = max(1, ringStepWidth ?? 44)
        self.cardinalBiasDegrees = max(0, cardinalBiasDegrees ?? 6)
        self.antiSpinCutoffDegrees = (antiSpinCutoffDegrees ?? 179).clamped(to: 90...180)
        self.originCrossingDegrees = (originCrossingDegrees ?? 150).clamped(to: 90...180)
        self.swipeStepThreshold = max(1, swipeStepThreshold ?? 40)
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let field = { (key: CodingKeys) throws -> Double? in try fields.decodeIfPresent(Double.self, forKey: key) }
        try self.init(
            outerRadius: field(.outerRadius), innerRadius: field(.innerRadius), deadzoneRadius: field(.deadzoneRadius), commitRadius: field(.commitRadius), cancelRadius: field(.cancelRadius),
            ringStepWidth: field(.ringStepWidth), cardinalBiasDegrees: field(.cardinalBiasDegrees), antiSpinCutoffDegrees: field(.antiSpinCutoffDegrees),
            originCrossingDegrees: field(.originCrossingDegrees), swipeStepThreshold: field(.swipeStepThreshold))
    }

    // --- [GEOMETRY]

    public func origin(for cursor: CGPoint, in bounds: CGRect) -> CGPoint { cursor.clamped(to: bounds.insetBy(dx: min(outerRadius, bounds.width / 2), dy: min(outerRadius, bounds.height / 2))) }
}

public enum RadialOutcome: Hashable, Sendable {
    case center
    case slot(index: Int, ring: Int)
    case resumeCurrent
    case cancelled
}

public struct RadialState: Hashable, Sendable {
    // --- [PROPERTIES]

    public let origin: CGPoint
    public let slotCount: Int
    public let lastAngleDegrees: Double?
    public let unwrappedAngleDegrees: Double
    public let currentSlot: Int?
    public let ringIndex: Int
    public let maxVisitedRing: Int
    public let cancelled: Bool
    public let accumulatedDelta: CGVector
    private let pointer: CGPoint?

    public var virtualPointer: CGPoint { CGPoint(x: origin.x + accumulatedDelta.dx, y: origin.y + accumulatedDelta.dy) }

    // --- [INITIALIZATION]

    public init(
        origin: CGPoint, slotCount: Int = 8, lastAngleDegrees: Double? = nil, unwrappedAngleDegrees: Double = 0, currentSlot: Int? = nil, ringIndex: Int = 0, maxVisitedRing: Int = 0,
        cancelled: Bool = false, pointer: CGPoint? = nil, accumulatedDelta: CGVector = .zero
    ) {
        self.origin = origin
        self.slotCount = max(1, slotCount)
        self.lastAngleDegrees = lastAngleDegrees
        self.unwrappedAngleDegrees = unwrappedAngleDegrees
        self.currentSlot = currentSlot
        self.ringIndex = ringIndex
        self.maxVisitedRing = maxVisitedRing
        self.cancelled = cancelled
        self.pointer = pointer
        self.accumulatedDelta = accumulatedDelta
    }

    // --- [TRACKING]

    public func moving(to pointer: CGPoint, by movement: CGVector? = nil, metrics: RadialMetrics = .standard) -> (state: Self, outcome: RadialOutcome) {
        let previous = self.pointer ?? origin
        let step = movement ?? CGVector(dx: pointer.x - previous.x, dy: pointer.y - previous.y)
        let displacement = CGVector(dx: accumulatedDelta.dx + step.dx, dy: accumulatedDelta.dy + step.dy)
        let distance = Double(hypot(displacement.dx, displacement.dy))
        let angle = Self.degrees(of: displacement)
        let turn = lastAngleDegrees.map { last in (angle - last).remainder(dividingBy: 360) } ?? 0
        let ring = Int(max(0, distance - metrics.innerRadius) / metrics.ringStepWidth)
        let crossed = abs(turn) >= metrics.originCrossingDegrees
        let inside = distance < metrics.commitRadius
        let outcome: RadialOutcome =
            switch (distance, currentSlot, cancelled) {
            case (..<metrics.cancelRadius, _?, _), (..<metrics.commitRadius, _, true): .cancelled
            case (..<metrics.commitRadius, nil, _): .center
            case (..<metrics.commitRadius, _?, _): .resumeCurrent
            case (_, _?, false) where ring < maxVisitedRing && !crossed: .resumeCurrent
            case (_, _, _): .slot(index: slotIndex(at: angle, bias: metrics.cardinalBiasDegrees), ring: ring)
            }
        let selection: (slot: Int?, ring: Int, reach: Int) =
            switch outcome {
            case .center, .cancelled: (nil, 0, maxVisitedRing)
            case .resumeCurrent: (currentSlot, ringIndex, maxVisitedRing)
            case .slot(let index, let ring): (index, ring, crossed || cancelled ? ring : max(maxVisitedRing, ring))
            }
        let next = Self(
            origin: origin, slotCount: slotCount, lastAngleDegrees: inside ? lastAngleDegrees : angle,
            unwrappedAngleDegrees: unwrappedAngleDegrees + (inside || abs(turn) >= metrics.antiSpinCutoffDegrees ? 0 : turn), currentSlot: selection.slot, ringIndex: selection.ring,
            maxVisitedRing: selection.reach, cancelled: outcome == .cancelled, pointer: pointer, accumulatedDelta: displacement)
        return (next, outcome)
    }

    public func steering(by delta: CGVector = .zero, rings: Int = 0, metrics: RadialMetrics = .standard) -> Self {
        let swipe: Double? = hypot(delta.dx, delta.dy) >= metrics.swipeStepThreshold ? Self.degrees(of: delta) : nil
        let ring = max(0, ringIndex + rings)
        return Self(
            origin: origin, slotCount: slotCount, lastAngleDegrees: swipe ?? lastAngleDegrees, unwrappedAngleDegrees: unwrappedAngleDegrees,
            currentSlot: swipe.map { angle in slotIndex(at: angle, bias: metrics.cardinalBiasDegrees) } ?? currentSlot, ringIndex: ring, maxVisitedRing: max(maxVisitedRing, ring),
            cancelled: cancelled && swipe == nil, pointer: pointer, accumulatedDelta: swipe.map { _ in delta } ?? accumulatedDelta)
    }

    // --- [ANGLES]

    private static func degrees(of vector: CGVector) -> Double {
        let degrees = Double(atan2(vector.dx, -vector.dy)) * (180 / .pi)
        return degrees < 0 ? degrees + 360 : degrees
    }

    private func slotIndex(at degrees: Double, bias: Double) -> Int {
        let sector = 360 / Double(slotCount)
        let cardinal = (degrees / 90).rounded()
        let snaps = bias > 0 && slotCount.isMultiple(of: 4) && abs(degrees - cardinal * 90) <= sector / 2 + min(bias, sector * 0.4)
        return snaps ? Int(cardinal) * slotCount / 4 % slotCount : Int((degrees + sector / 2).truncatingRemainder(dividingBy: 360) / sector) % slotCount
    }
}
