public import CoreGraphics
internal import Desktop

// --- [TYPES] ---------------------------------------------------------------------------

public struct RadialMetrics: Hashable, Codable, Sendable {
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
    public let magnifyStepThreshold: Double

    public static let standard = Self()

    public init(
        outerRadius: Double? = nil, innerRadius: Double? = nil, deadzoneRadius: Double? = nil, commitRadius: Double? = nil, cancelRadius: Double? = nil, ringStepWidth: Double? = nil,
        cardinalBiasDegrees: Double? = nil, antiSpinCutoffDegrees: Double? = nil, originCrossingDegrees: Double? = nil, swipeStepThreshold: Double? = nil, magnifyStepThreshold: Double? = nil
    ) {
        let finite = { (value: Double?, fallback: Double) in value.flatMap { $0.isFinite ? $0 : nil } ?? fallback }
        self.innerRadius = max(0, finite(innerRadius, 34))
        self.deadzoneRadius = max(0, finite(deadzoneRadius, 18))
        self.commitRadius = max(0, finite(commitRadius, max(self.innerRadius, self.deadzoneRadius)))
        self.cancelRadius = min(self.commitRadius, max(0, finite(cancelRadius, self.deadzoneRadius)))
        self.outerRadius = max(1, finite(outerRadius, 110), self.innerRadius, self.deadzoneRadius, self.commitRadius)
        self.ringStepWidth = max(1, finite(ringStepWidth, 44))
        self.cardinalBiasDegrees = max(0, finite(cardinalBiasDegrees, 6))
        self.antiSpinCutoffDegrees = min(180, max(90, finite(antiSpinCutoffDegrees, 179)))
        self.originCrossingDegrees = min(180, max(90, finite(originCrossingDegrees, 150)))
        self.swipeStepThreshold = max(1, finite(swipeStepThreshold, 40))
        self.magnifyStepThreshold = max(0.01, finite(magnifyStepThreshold, 0.15))
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let field = { (key: CodingKeys) throws(any Error) -> Double? in try fields.decodeIfPresent(Double.self, forKey: key) }
        self = try Self(
            outerRadius: field(.outerRadius), innerRadius: field(.innerRadius), deadzoneRadius: field(.deadzoneRadius), commitRadius: field(.commitRadius), cancelRadius: field(.cancelRadius),
            ringStepWidth: field(.ringStepWidth), cardinalBiasDegrees: field(.cardinalBiasDegrees), antiSpinCutoffDegrees: field(.antiSpinCutoffDegrees),
            originCrossingDegrees: field(.originCrossingDegrees), swipeStepThreshold: field(.swipeStepThreshold), magnifyStepThreshold: field(.magnifyStepThreshold))
    }

    public func origin(for cursor: CGPoint, in bounds: CGRect, fitting size: CGSize = .zero) -> CGPoint {
        let (x, y) = (max(outerRadius, size.width / 2), max(outerRadius, size.height / 2))
        return cursor.clamped(to: bounds.insetBy(dx: min(x, bounds.width / 2), dy: min(y, bounds.height / 2)))
    }

    package func sector(at index: Int, count: Int) -> (angle: Double, halfWidth: Double) {
        let width = 360 / Double(count)
        let stride = count / 4
        let bias = count > 4 && count.isMultiple(of: 4) ? min(cardinalBiasDegrees, width * 0.4) : 0
        let offset =
            switch bias {
            case 0: (start: 0.0, end: 0.0)
            default:
                switch index % stride {
                case 0: (start: -bias, end: bias)
                case let position: (start: position == 1 ? bias : 0, end: position == stride - 1 ? -bias : 0)
                }
            }
        return (Double(index) * width + (offset.start + offset.end) / 2, (width + offset.end - offset.start) / 2)
    }
}

public enum RadialOutcome: Hashable, Sendable {
    case center
    case slot(index: Int, ring: Int)
    case resumeCurrent
    case cancelled
}

public struct RadialState: Hashable, Sendable {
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
    private var magnificationStep = 0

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

    public var virtualPointer: CGPoint { CGPoint(x: origin.x + accumulatedDelta.dx, y: origin.y + accumulatedDelta.dy) }

    public func moving(to pointer: CGPoint, by movement: CGVector? = nil, metrics: RadialMetrics = .standard) -> (state: Self, outcome: RadialOutcome) {
        let previous = self.pointer ?? origin
        let step = movement ?? CGVector(dx: pointer.x - previous.x, dy: pointer.y - previous.y)
        let displacement = CGVector(dx: accumulatedDelta.dx + step.dx, dy: accumulatedDelta.dy + step.dy)
        let distance = Double(hypot(displacement.dx, displacement.dy))
        let angle = Self.degrees(of: displacement)
        let turn = lastAngleDegrees.map { last in (angle - last).remainder(dividingBy: 360) } ?? 0
        let ring = Int(exactly: (max(0, distance - metrics.innerRadius) / metrics.ringStepWidth).rounded(.towardZero)) ?? ringIndex
        let crossed = abs(turn) >= metrics.originCrossingDegrees
        let inside = distance < metrics.commitRadius
        let outcome: RadialOutcome =
            switch (distance, currentSlot, cancelled) {
            case (..<metrics.cancelRadius, _?, _), (..<metrics.commitRadius, _, true): .cancelled
            case (..<metrics.commitRadius, nil, _): .center
            case (..<metrics.commitRadius, _?, _): .resumeCurrent
            case (_, _?, false) where ring < maxVisitedRing && !crossed: .resumeCurrent
            case (_, _, _): .slot(index: slotIndex(at: angle, metrics: metrics), ring: ring)
            }
        let selection: (slot: Int?, ring: Int, reach: Int) =
            switch outcome {
            case .center, .cancelled: (nil, 0, maxVisitedRing)
            case .resumeCurrent: (currentSlot, ringIndex, maxVisitedRing)
            case .slot(let index, let ring): (index, ring, crossed || cancelled ? ring : max(maxVisitedRing, ring))
            }
        var next = Self(
            origin: origin, slotCount: slotCount, lastAngleDegrees: inside ? lastAngleDegrees : angle,
            unwrappedAngleDegrees: unwrappedAngleDegrees + (inside || abs(turn) >= metrics.antiSpinCutoffDegrees ? 0 : turn), currentSlot: selection.slot, ringIndex: selection.ring,
            maxVisitedRing: selection.reach, cancelled: outcome == .cancelled, pointer: pointer, accumulatedDelta: displacement)
        next.magnificationStep = magnificationStep
        return (next, outcome)
    }

    public func steering(by delta: CGVector = .zero, rings: Int = 0, metrics: RadialMetrics = .standard) -> Self {
        let swipe: Double? = hypot(delta.dx, delta.dy) >= metrics.swipeStepThreshold ? Self.degrees(of: delta) : nil
        let (sum, overflow) = ringIndex.addingReportingOverflow(rings)
        let ring = max(0, overflow ? (rings > 0 ? Int.max : 0) : sum)
        var next = Self(
            origin: origin, slotCount: slotCount, lastAngleDegrees: swipe ?? lastAngleDegrees, unwrappedAngleDegrees: unwrappedAngleDegrees,
            currentSlot: swipe.map { angle in slotIndex(at: angle, metrics: metrics) } ?? currentSlot, ringIndex: ring, maxVisitedRing: max(maxVisitedRing, ring), cancelled: cancelled && swipe == nil,
            pointer: pointer, accumulatedDelta: swipe.map { _ in delta } ?? accumulatedDelta)
        next.magnificationStep = magnificationStep
        return next
    }

    public func magnifying(to scale: Double, maxRings: Int, metrics: RadialMetrics) -> Self {
        let limit = Double(min(max(1, maxRings), Int.max / 4))
        let delta = min(limit, max(-limit, (scale - 1) / metrics.magnifyStepThreshold))
        let step = Int(exactly: delta.rounded(.towardZero)) ?? magnificationStep
        var next = steering(rings: step - magnificationStep, metrics: metrics)
        next.magnificationStep = step
        return next
    }

    public func stepping(slotOffset: Int = 0, ringDelta: Int = 0, maxRings: Int = 1, eligibleSlots: [Int]? = nil, metrics: RadialMetrics = .standard) -> Self {
        let candidates = (eligibleSlots ?? Array(0..<slotCount)).filter { (0..<slotCount).contains($0) }
        let clampedMaxRing = max(0, maxRings - 1)
        let nextRing = min(clampedMaxRing, max(0, ringIndex + ringDelta))
        let nextSlot: Int? =
            switch (slotOffset, candidates.isEmpty) {
            case (_, true): nil
            case (0, false): currentSlot.flatMap { candidates.contains($0) ? $0 : nil } ?? candidates.first
            case (let offset, false): RovingFocus.step(in: candidates, current: currentSlot, offset: offset, boundary: .wrap)
            }
        let angle = nextSlot.map { metrics.sector(at: $0, count: slotCount).angle } ?? lastAngleDegrees
        var next = Self(
            origin: origin, slotCount: slotCount, lastAngleDegrees: angle, unwrappedAngleDegrees: angle ?? unwrappedAngleDegrees, currentSlot: nextSlot, ringIndex: nextRing,
            maxVisitedRing: max(maxVisitedRing, nextRing), cancelled: false, pointer: pointer, accumulatedDelta: accumulatedDelta)
        next.magnificationStep = magnificationStep
        return next
    }

    public func stepping(toward heading: Double, hasCenter: Bool = false, eligibleSlots: [Int]? = nil, metrics: RadialMetrics = .standard) -> Self {
        let gaps = (eligibleSlots ?? Array(0..<slotCount)).filter { (0..<slotCount).contains($0) }.map { slot in
            (slot: slot, gap: (heading - metrics.sector(at: slot, count: slotCount).angle).remainder(dividingBy: 360))
        }
        let next: Int? =
            switch gaps.first(where: { $0.slot == currentSlot })?.gap {
            case nil: gaps.min { first, second in abs(first.gap) < abs(second.gap) }?.slot
            case let turn? where hasCenter && abs(turn) >= metrics.originCrossingDegrees: nil
            case let turn?: gaps.filter { abs($0.gap) + 1 < abs(turn) }.min { first, second in abs(turn - first.gap) < abs(turn - second.gap) }?.slot ?? currentSlot
            }
        let angle = next.map { metrics.sector(at: $0, count: slotCount).angle } ?? lastAngleDegrees
        var state = Self(
            origin: origin, slotCount: slotCount, lastAngleDegrees: angle, unwrappedAngleDegrees: angle ?? unwrappedAngleDegrees, currentSlot: next, ringIndex: next == nil ? 0 : ringIndex,
            maxVisitedRing: maxVisitedRing, pointer: pointer, accumulatedDelta: accumulatedDelta)
        state.magnificationStep = magnificationStep
        return state
    }

    private static func degrees(of vector: CGVector) -> Double {
        let degrees = Double(atan2(vector.dx, -vector.dy)) * (180 / .pi)
        return degrees < 0 ? degrees + 360 : degrees
    }

    private func slotIndex(at degrees: Double, metrics: RadialMetrics) -> Int {
        let width = 360 / Double(slotCount)
        let nominal = (degrees + width / 2).truncatingRemainder(dividingBy: 360) / width
        let index = (Int(exactly: nominal.rounded(.towardZero)) ?? 0) % slotCount
        let cardinal = (Int(exactly: (degrees / 90).rounded()) ?? 0) % 4 * (slotCount / 4)
        let sector = metrics.sector(at: cardinal, count: slotCount)
        return metrics.cardinalBiasDegrees > 0 && slotCount.isMultiple(of: 4) && abs((degrees - sector.angle).remainder(dividingBy: 360)) <= sector.halfWidth ? cardinal : index
    }
}
