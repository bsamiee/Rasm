internal import Errors
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct StripDynamicsPolicy: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let response: Double
    public let dampingRatio: Double
    public let settlingThreshold: Double
    public let decelerationRate: Double
    public let velocityHistoryWindow: Double
    public let overscrollLimit: Double
    public let overscrollRubberBandFactor: Double

    // --- [INITIALIZATION]

    public static let standard = Self()

    public init(
        response: Double? = nil, dampingRatio: Double? = nil, settlingThreshold: Double? = nil, decelerationRate: Double? = nil, velocityHistoryWindow: Double? = nil, overscrollLimit: Double? = nil,
        overscrollRubberBandFactor: Double? = nil
    ) {
        self.response = max(0.01, response ?? 0.35)
        self.dampingRatio = max(0.05, dampingRatio ?? 1)
        self.settlingThreshold = max(1e-4, settlingThreshold ?? 0.25)
        self.decelerationRate = (decelerationRate ?? 0.998).clamped(to: 0.9...0.9999)
        self.velocityHistoryWindow = max(0.01, velocityHistoryWindow ?? 0.08)
        self.overscrollLimit = max(1, overscrollLimit ?? 120)
        self.overscrollRubberBandFactor = (overscrollRubberBandFactor ?? 0.55).clamped(to: 0.05...1)
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let field = { (key: CodingKeys) throws -> Double? in try fields.decodeIfPresent(Double.self, forKey: key) }
        try self.init(
            response: field(.response), dampingRatio: field(.dampingRatio), settlingThreshold: field(.settlingThreshold), decelerationRate: field(.decelerationRate),
            velocityHistoryWindow: field(.velocityHistoryWindow), overscrollLimit: field(.overscrollLimit), overscrollRubberBandFactor: field(.overscrollRubberBandFactor))
    }

    // --- [SPRING]

    public var angularFrequency: Double { 2 * .pi / response }

    public func spring(displacement: Double, velocity: Double, at time: Double) -> (displacement: Double, velocity: Double) {
        let omega = angularFrequency
        let elapsed = max(0, time)
        let decay = dampingRatio * omega
        let spread = omega * sqrt(abs((dampingRatio - 1) * (dampingRatio + 1)))
        let (rate, cosine, sine): (Double, Double, Double) =
            switch dampingRatio {
            case ..<1: (-decay, cos(spread * elapsed), sin(spread * elapsed) / spread)
            case 1: (-decay, 1, elapsed)
            default: (-omega * omega / (decay + spread), 1 + expm1(-2 * spread * elapsed) / 2, -expm1(-2 * spread * elapsed) / (2 * spread))
            }
        let envelope = exp(rate * elapsed)
        return (envelope * (cosine * displacement + sine * (velocity + decay * displacement)), envelope * (cosine * velocity - sine * (omega * omega * displacement + decay * velocity)))
    }

    public func springDuration(displacement: Double, velocity: Double) -> Double {
        let settled = { (time: Double) -> Bool in
            let state = spring(displacement: displacement, velocity: velocity, at: time)
            return hypot(state.displacement, state.velocity / angularFrequency) <= settlingThreshold
        }
        let bound = sequence(first: 0) { (time: Double) -> Double? in max(response, time * 2) }.first { (time: Double) -> Bool in !time.isFinite || settled(time) } ?? .infinity
        let halvings = bound.isFinite ? Int(max(0, log2(bound / 1e-4)).rounded(.up)) : 0
        return (0..<halvings).reduce((lower: 0.0, upper: bound)) { (bracket: (lower: Double, upper: Double), _: Int) -> (lower: Double, upper: Double) in
            let middle = (bracket.lower + bracket.upper) / 2
            return settled(middle) ? (bracket.lower, middle) : (middle, bracket.upper)
        }.upper
    }

    // --- [COAST]

    public func coast(velocity: Double, at time: Double) -> (travel: Double, velocity: Double) { (-velocity / friction * expm1(-friction * max(0, time)), velocity * exp(-friction * max(0, time))) }

    public func coastDuration(velocity: Double) -> Double { max(0, log(abs(velocity) / (friction * settlingThreshold)) / friction) }

    private var friction: Double { -1000 * log(decelerationRate) }

    // --- [OVERSCROLL]

    public func rubberBand(_ offset: Double, within range: ClosedRange<Double>) -> Double {
        let boundary = min(max(range.lowerBound, offset), range.upperBound)
        let excess = (offset - boundary) * overscrollRubberBandFactor
        return boundary + excess / (1 + abs(excess) / overscrollLimit)
    }
}

public struct SwipeVelocityTracker: Hashable, Sendable {
    // --- [PROPERTIES]

    public struct Sample: Hashable, Sendable {
        public let position: Double
        public let time: Double
    }

    public let samples: [Sample]
    public let windowDuration: Double

    // --- [SAMPLING]

    public var estimatedVelocity: Double {
        switch (samples.first, samples.last) {
        case let (first?, last?) where last.time - first.time > 1e-5: (last.position - first.position) / (last.time - first.time)
        default: 0
        }
    }

    public func recording(position: Double, at time: Double) -> Self {
        Self(samples: samples.filter { (sample: Sample) -> Bool in sample.time >= time - windowDuration } + [Sample(position: position, time: time)], windowDuration: windowDuration)
    }
}

extension SwipeVelocityTracker { public init(policy: StripDynamicsPolicy = .standard) { self.init(samples: [], windowDuration: policy.velocityHistoryWindow) } }
