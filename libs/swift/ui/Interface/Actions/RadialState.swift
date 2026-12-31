public import CoreGraphics
internal import Desktop

// --- [TYPES] ---------------------------------------------------------------------------

public struct RadialMetrics: Hashable, Codable, Sendable {
    public static let standard = Self()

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

    public func sector(at index: Int, count: Int) -> (angle: Double, halfWidth: Double) {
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
    public enum Release: Hashable, Sendable {
        case latched
        case cancelled
        case slot(index: Int, ring: Int)
    }

    public let origin: CGPoint
    public let slotCount: Int
    public private(set) var lastAngleDegrees: Double?
    public private(set) var unwrappedAngleDegrees: Double
    public private(set) var currentSlot: Int?
    public private(set) var ringIndex: Int
    public private(set) var maxVisitedRing: Int
    public private(set) var cancelled: Bool
    public private(set) var accumulatedDelta: CGVector
    private var pointer: CGPoint?
    private var hasMoved = false
    private var magnificationStep: Int128 = 0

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
        hasMoved = accumulatedDelta != .zero
    }

    public var virtualPointer: CGPoint { CGPoint(x: origin.x + accumulatedDelta.dx, y: origin.y + accumulatedDelta.dy) }

    public func release(acceptingOnClick: Bool = false) -> Release {
        switch currentSlot {
        case _ where cancelled: .cancelled
        case _ where !hasMoved: .latched
        case nil: .cancelled
        case let index?: acceptingOnClick ? .latched : .slot(index: index, ring: ringIndex)
        }
    }

    public func moving(to pointer: CGPoint, by movement: CGVector? = nil, within limit: Double = .infinity, metrics: RadialMetrics = .standard) -> (state: Self, outcome: RadialOutcome) {
        let previous = self.pointer ?? origin
        let step = movement ?? CGVector(dx: pointer.x - previous.x, dy: pointer.y - previous.y)
        let travel = CGVector(dx: accumulatedDelta.dx + step.dx, dy: accumulatedDelta.dy + step.dy)
        let length = Double(hypot(travel.dx, travel.dy))
        let distance = min(length, max(0, limit))
        let displacement = distance < length ? CGVector(dx: travel.dx * distance / length, dy: travel.dy * distance / length) : travel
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
        var next = self
        next.hasMoved = hasMoved || step != .zero
        (next.currentSlot, next.ringIndex, next.maxVisitedRing) =
            switch outcome {
            case .center, .cancelled: (nil, 0, maxVisitedRing)
            case .resumeCurrent: (currentSlot, ringIndex, maxVisitedRing)
            case .slot(let index, let ring): (index, ring, crossed || cancelled ? ring : max(maxVisitedRing, ring))
            }
        next.lastAngleDegrees = inside ? lastAngleDegrees : angle
        next.unwrappedAngleDegrees += inside || abs(turn) >= metrics.antiSpinCutoffDegrees ? 0 : turn
        (next.cancelled, next.pointer, next.accumulatedDelta) = (outcome == .cancelled, pointer, displacement)
        return (next, outcome)
    }

    public func steering(by delta: CGVector = .zero, rings: Int = 0, metrics: RadialMetrics = .standard) -> Self {
        var next = self
        next.ringIndex = ring(offsetBy: Int128(rings))
        next.maxVisitedRing = max(maxVisitedRing, next.ringIndex)
        let angle = Self.degrees(of: delta)
        next.hasMoved = hasMoved || delta != .zero
        (next.lastAngleDegrees, next.currentSlot, next.cancelled, next.accumulatedDelta) =
            Double(hypot(delta.dx, delta.dy)) >= metrics.swipeStepThreshold
            ? (angle, slotIndex(at: angle, metrics: metrics), false, delta) : (lastAngleDegrees, currentSlot, cancelled, accumulatedDelta)
        return next
    }

    public func magnifying(to scale: Double, maxRings: Int, metrics: RadialMetrics) -> Self {
        let limit = Int128(max(1, maxRings))
        let quotient = ((scale - 1) / metrics.magnifyStepThreshold).rounded(.towardZero)
        let step = scale.isFinite ? min(limit, max(-limit, Int128(exactly: quotient) ?? (quotient < 0 ? -limit : limit))) : magnificationStep
        var next = self
        next.ringIndex = ring(offsetBy: step - magnificationStep)
        next.maxVisitedRing = max(maxVisitedRing, next.ringIndex)
        next.magnificationStep = step
        return next
    }

    public func stepping(slotOffset: Int = 0, ringDelta: Int = 0, maxRings: Int = 1, eligibleSlots: [Int]? = nil, metrics: RadialMetrics = .standard) -> Self {
        let nextRing = min(max(1, maxRings) - 1, ring(offsetBy: Int128(ringDelta)))
        let next = RovingFocus.step(in: candidates(in: eligibleSlots), current: currentSlot, offset: slotOffset, boundary: .wrap)
        return selecting(next, ring: nextRing, reach: max(maxVisitedRing, nextRing), metrics: metrics)
    }

    public func stepping(toward heading: Double, hasCenter: Bool = false, eligibleSlots: [Int]? = nil, metrics: RadialMetrics = .standard) -> Self {
        let gaps = candidates(in: eligibleSlots).map { slot in (slot: slot, gap: (heading - metrics.sector(at: slot, count: slotCount).angle).remainder(dividingBy: 360)) }
        let next: Int? =
            switch gaps.first(where: { $0.slot == currentSlot })?.gap {
            case nil: gaps.min { first, second in abs(first.gap) < abs(second.gap) }?.slot
            case let turn? where hasCenter && abs(turn) >= metrics.originCrossingDegrees: nil
            case let turn?: gaps.lazy.filter { abs($0.gap) < abs(turn) }.min { first, second in abs(turn - first.gap) < abs(turn - second.gap) }?.slot ?? currentSlot
            }
        return selecting(next, ring: next == nil ? 0 : ringIndex, reach: maxVisitedRing, metrics: metrics)
    }

    public func nearest<ID: Hashable>(
        among roots: [(id: ID, center: CGPoint)], children: [(id: ID, center: CGPoint)], of folder: ID?, within reach: CGFloat, rootPreference: CGFloat, metrics: RadialMetrics
    ) -> ID? {
        let pointer = virtualPointer
        let admitted = hypot(accumulatedDelta.dx, accumulatedDelta.dy) >= metrics.deadzoneRadius ? reach : -1
        func closest(in entries: [(id: ID, center: CGPoint)]) -> (id: ID, center: CGPoint, distance: CGFloat)? {
            entries.lazy.map { entry in (entry.id, entry.center, hypot(entry.center.x - pointer.x, entry.center.y - pointer.y)) }.filter { $0.2 <= admitted }.min { first, second in first.2 < second.2
            }
        }
        return switch (closest(in: roots), closest(in: children)) {
        case (let root?, let child?) where root.id != folder && root.distance <= rootPreference * hypot(root.center.x - child.center.x, root.center.y - child.center.y): root.id
        case (_, let child?): child.id
        case (let root?, nil): root.id
        case (nil, nil): nil
        }
    }

    static func degrees(of vector: CGVector) -> Double {
        let degrees = Double(atan2(vector.dx, -vector.dy)) * (180 / .pi)
        return degrees < 0 ? degrees + 360 : degrees
    }

    private func ring(offsetBy delta: Int128) -> Int { Int(clamping: max(0, Int128(ringIndex) + delta)) }

    private func candidates(in slots: [Int]?) -> [Int] {
        let indices = 0..<slotCount
        return slots?.filter(indices.contains) ?? Array(indices)
    }

    private func selecting(_ slot: Int?, ring: Int, reach: Int, metrics: RadialMetrics) -> Self {
        let angle = slot.map { metrics.sector(at: $0, count: slotCount).angle } ?? lastAngleDegrees
        var state = self
        (state.lastAngleDegrees, state.unwrappedAngleDegrees) = (angle, angle ?? unwrappedAngleDegrees)
        (state.currentSlot, state.ringIndex, state.maxVisitedRing, state.cancelled) = (slot, ring, reach, false)
        return state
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
