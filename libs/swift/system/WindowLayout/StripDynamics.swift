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
        response: Double = 0.35,
        dampingRatio: Double = 1.0,
        settlingThreshold: Double = 0.25,
        decelerationRate: Double = 0.998,
        velocityHistoryWindow: Double = 0.08,
        overscrollLimit: Double = 120,
        overscrollRubberBandFactor: Double = 0.55,
    ) {
        self.response = max(0.01, response)
        self.dampingRatio = max(0.05, dampingRatio)
        self.settlingThreshold = max(1e-4, settlingThreshold)
        self.decelerationRate = min(max(0.9, decelerationRate), 0.9999)
        self.velocityHistoryWindow = max(0.01, velocityHistoryWindow)
        self.overscrollLimit = max(1, overscrollLimit)
        self.overscrollRubberBandFactor = min(max(0.05, overscrollRubberBandFactor), 1.0)
    }
}

public struct SpringOscillator: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let initialDisplacement: Double
    public let initialVelocity: Double
    public let target: Double
    public let response: Double
    public let dampingRatio: Double
    public let settlingThreshold: Double

    // --- [INITIALIZATION]

    public init(value: Double, target: Double, policy: StripDynamicsPolicy, velocity: Double = 0) {
        self.initialDisplacement = value - target
        self.initialVelocity = velocity
        self.target = target
        self.response = policy.response
        self.dampingRatio = policy.dampingRatio
        self.settlingThreshold = policy.settlingThreshold
    }

    public init(
        value: Double,
        target: Double,
        velocity: Double = 0,
        response: Double = StripDynamicsPolicy.standard.response,
        dampingRatio: Double = StripDynamicsPolicy.standard.dampingRatio,
        settlingThreshold: Double = StripDynamicsPolicy.standard.settlingThreshold,
    ) {
        self.init(
            value: value,
            target: target,
            policy: StripDynamicsPolicy(
                response: response,
                dampingRatio: dampingRatio,
                settlingThreshold: settlingThreshold,
            ),
            velocity: velocity,
        )
    }

    // --- [KINEMATICS]

    public var angularFrequency: Double { (2 * .pi) / response }

    public func position(at time: Double) -> Double { target + displacement(at: time) }
    public func velocity(at time: Double) -> Double { state(at: time).velocity }
    public func displacement(at time: Double) -> Double { state(at: time).displacement }

    public func offsetBy(_ delta: Double) -> Self {
        Self(
            value: (target + initialDisplacement) + delta,
            target: target + delta,
            velocity: initialVelocity,
            response: response,
            dampingRatio: dampingRatio,
            settlingThreshold: settlingThreshold,
        )
    }

    private enum DampingRegime: Sendable {
        case underdamped(frequency: Double, decay: Double)
        case critical(decay: Double)
        case overdamped(slowRoot: Double, fastRoot: Double)

        init(frequency omega: Double, ratio: Double) {
            let decay = ratio * omega
            let root = ratio + sqrt(max(0, (ratio - 1) * (ratio + 1)))
            self =
                switch ratio {
                    case ..<1: .underdamped(frequency: omega * sqrt((1 - ratio) * (1 + ratio)), decay: decay)
                    case 1: .critical(decay: decay)
                    default: .overdamped(slowRoot: -omega / root, fastRoot: -omega * root)
                }
        }

        func basis(at time: Double) -> (cosine: Double, sine: Double) {
            switch self {
                case .underdamped(let frequency, let decay):
                    let envelope = exp(-decay * time)
                    return (envelope * cos(frequency * time), envelope * sin(frequency * time) / frequency)
                case .critical(let decay):
                    let envelope = exp(-decay * time)
                    return (envelope, envelope * time)
                case .overdamped(let slow, let fast):
                    let envelope = exp(slow * time)
                    return ((envelope + exp(fast * time)) / 2, envelope * -expm1((fast - slow) * time) / (slow - fast))
            }
        }
    }

    private func state(at time: Double) -> (displacement: Double, velocity: Double) {
        let omega = angularFrequency
        let decay = dampingRatio * omega
        let (cosine, sine) = DampingRegime(frequency: omega, ratio: dampingRatio).basis(at: max(0, time))
        return (
            cosine * initialDisplacement + sine * (initialVelocity + decay * initialDisplacement),
            cosine * initialVelocity - sine * (omega * omega * initialDisplacement + decay * initialVelocity),
        )
    }

    // --- [SETTLING]

    public func settlingDuration() -> Double { settlingDuration(threshold: settlingThreshold) }

    public func settlingDuration(threshold: Double) -> Double {
        let threshold = max(1e-5, threshold)
        guard !isSettled(at: 0, threshold: threshold) else { return 0 }
        let doubles = sequence(first: response) { (time: Double) -> Double? in time.isFinite ? time * 2 : nil }
        let high: Double = doubles.first { time in !time.isFinite || isSettled(at: time, threshold: threshold) } ?? .infinity
        guard high.isFinite else { return high }
        return sequence(state: (lower: 0.0, upper: high)) { bracket -> (time: Double, converged: Bool)? in
            let mid = bracket.lower + (bracket.upper - bracket.lower) / 2
            let converged = bracket.upper - bracket.lower <= 1e-4 || mid == bracket.lower || mid == bracket.upper
            bracket = isSettled(at: mid, threshold: threshold) ? (bracket.lower, mid) : (mid, bracket.upper)
            return (bracket.upper, converged)
        }.first(where: \.converged)?.time ?? high
    }

    private func isSettled(at time: Double, threshold: Double) -> Bool {
        let sample = state(at: time)
        return hypot(sample.displacement, sample.velocity / angularFrequency) <= threshold
    }
}

public struct DecelerationCurve: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let initialValue: Double
    public let initialVelocity: Double
    public let decelerationRate: Double

    public init(initialValue: Double, initialVelocity: Double, policy: StripDynamicsPolicy) {
        self.initialValue = initialValue
        self.initialVelocity = initialVelocity
        self.decelerationRate = policy.decelerationRate
    }

    public init(initialValue: Double, initialVelocity: Double, decelerationRate: Double = StripDynamicsPolicy.standard.decelerationRate) {
        self.init(initialValue: initialValue, initialVelocity: initialVelocity, policy: StripDynamicsPolicy(decelerationRate: decelerationRate))
    }

    // --- [KINEMATICS]

    private var decayCoefficient: Double { -1000 * log(decelerationRate) }
    public var restingValue: Double { initialValue + initialVelocity / decayCoefficient }

    public func value(at time: Double) -> Double {
        initialValue - (initialVelocity / decayCoefficient) * expm1(-decayCoefficient * max(0, time))
    }

    public func velocity(at time: Double) -> Double { initialVelocity * exp(-decayCoefficient * max(0, time)) }

    public func duration(threshold: Double = 0.5) -> Double {
        let speed = abs(initialVelocity)
        guard speed > threshold else { return 0 }
        return log(speed / threshold) / decayCoefficient
    }
}

public struct CubicBezierCurve: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let p1x: Double
    public let p1y: Double
    public let p2x: Double
    public let p2y: Double

    // --- [INITIALIZATION]

    public static let easeOut = Self(p1x: 0.0, p1y: 0.0, p2x: 0.58, p2y: 1.0)
    public static let easeInOut = Self(p1x: 0.42, p1y: 0.0, p2x: 0.58, p2y: 1.0)
    public static let linear = Self(p1x: 0.0, p1y: 0.0, p2x: 1.0, p2y: 1.0)

    public init(p1x: Double, p1y: Double, p2x: Double, p2y: Double) {
        self.p1x = min(max(0, p1x), 1)
        self.p1y = p1y
        self.p2x = min(max(0, p2x), 1)
        self.p2y = p2y
    }

    // --- [EVALUATION]

    public func value(atProgress progress: Double) -> Double {
        let x = min(max(0, progress), 1)
        guard x > 0, x < 1 else { return x }
        let t =
            sequence(state: (lower: 0.0, upper: 1.0, estimate: x)) { bracket -> (estimate: Double, converged: Bool)? in
                let estimate = bracket.estimate
                let error = Self.sample(at: estimate, first: p1x, second: p2x) - x
                let lower = error < 0 ? estimate : bracket.lower
                let upper = error > 0 ? estimate : bracket.upper
                let converged = error == 0 || upper - lower <= 1e-10
                let slope = derivative(at: estimate)
                let candidate = estimate - error / slope
                let next = lower < candidate && candidate < upper ? candidate : (lower + upper) / 2
                bracket = (lower, upper, next)
                return (estimate, converged)
            }.first(where: \.converged)?.estimate ?? x
        return Self.sample(at: t, first: p1y, second: p2y)
    }

    private static func sample(at t: Double, first: Double, second: Double) -> Double {
        let inv = 1 - t
        return 3 * inv * inv * t * first + 3 * inv * t * t * second + t * t * t
    }

    private func derivative(at t: Double) -> Double {
        let inv = 1 - t
        return 3 * inv * inv * p1x + 6 * inv * t * (p2x - p1x) + 3 * t * t * (1 - p2x)
    }
}

public struct SwipeVelocityTracker: Hashable, Sendable {
    // --- [PROPERTIES]

    public struct Sample: Hashable, Sendable {
        public let position: Double
        public let time: Double

        public init(position: Double, time: Double) {
            self.position = position
            self.time = time
        }
    }

    public let samples: [Sample]
    public let windowDuration: Double

    // --- [INITIALIZATION]

    public init(policy: StripDynamicsPolicy, samples: [Sample] = []) {
        self.samples = samples
        self.windowDuration = policy.velocityHistoryWindow
    }

    public init(samples: [Sample] = [], windowDuration: Double = StripDynamicsPolicy.standard.velocityHistoryWindow) {
        self.init(policy: StripDynamicsPolicy(velocityHistoryWindow: windowDuration), samples: samples)
    }

    // --- [SAMPLING]

    public func recording(position: Double, at time: Double) -> Self {
        let retained = samples.filter { sample in sample.time >= time - windowDuration } + [Sample(position: position, time: time)]
        return Self(samples: retained, windowDuration: windowDuration)
    }

    public var estimatedVelocity: Double {
        guard let first = samples.first, let last = samples.last else { return 0 }
        let dt = last.time - first.time
        return dt > 1e-5 ? (last.position - first.position) / dt : 0
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum StripOverscroll: Sendable {
    public static func rubberBand(offset: Double, within range: ClosedRange<Double>, policy: StripDynamicsPolicy) -> Double {
        let boundary =
            switch offset {
                case ..<range.lowerBound: range.lowerBound
                case range.upperBound...: range.upperBound
                default: offset
            }
        let excess = offset - boundary
        let scaled = excess * policy.overscrollRubberBandFactor
        return boundary + scaled / (1 + abs(scaled) / policy.overscrollLimit)
    }

    public static func rubberBand(
        offset: Double,
        within range: ClosedRange<Double>,
        limit: Double = StripDynamicsPolicy.standard.overscrollLimit,
        factor: Double = StripDynamicsPolicy.standard.overscrollRubberBandFactor,
    ) -> Double {
        rubberBand(offset: offset, within: range, policy: StripDynamicsPolicy(overscrollLimit: limit, overscrollRubberBandFactor: factor))
    }
}
