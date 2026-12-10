import Foundation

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

    // --- [CONSTANTS]

    public static let standard = Self(
        response: 0.35,
        dampingRatio: 1.0,
        settlingThreshold: 0.25,
        decelerationRate: 0.998,
        velocityHistoryWindow: 0.08,
        overscrollLimit: 120,
        overscrollRubberBandFactor: 0.55,
    )

    // --- [INITIALIZATION]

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

    // --- [INITIALIZATION]

    public init(
        value: Double,
        target: Double,
        velocity: Double = 0,
        response: Double = 0.35,
        dampingRatio: Double = 1.0,
    ) {
        self.initialDisplacement = value - target
        self.initialVelocity = velocity
        self.target = target
        self.response = max(0.01, response)
        self.dampingRatio = max(0.05, dampingRatio)
    }

    // --- [KINEMATICS]

    public var angularFrequency: Double {
        (2 * .pi) / response
    }

    public func position(at time: Double) -> Double {
        target + displacement(at: max(0, time))
    }

    public func velocity(at time: Double) -> Double {
        let t = max(0, time)
        let omega = angularFrequency
        let zeta = dampingRatio
        let x0 = initialDisplacement
        let v0 = initialVelocity
        if abs(zeta - 1.0) < 1e-6 {
            let decay = exp(-omega * t)
            let c1 = x0
            let c2 = v0 + omega * x0
            return decay * (c2 - omega * (c1 + c2 * t))
        }
        if zeta < 1.0 {
            let omegaD = omega * sqrt(1 - zeta * zeta)
            let decay = exp(-zeta * omega * t)
            let a = x0
            let b = (v0 + zeta * omega * x0) / omegaD
            let cosTerm = cos(omegaD * t)
            let sinTerm = sin(omegaD * t)
            let posRel = a * cosTerm + b * sinTerm
            let dPosRel = -a * omegaD * sinTerm + b * omegaD * cosTerm
            return decay * (dPosRel - zeta * omega * posRel)
        }
        let root = omega * sqrt(zeta * zeta - 1)
        let r1 = -zeta * omega + root
        let r2 = -zeta * omega - root
        let c1 = (v0 - r2 * x0) / (r1 - r2)
        let c2 = x0 - c1
        return c1 * r1 * exp(r1 * t) + c2 * r2 * exp(r2 * t)
    }

    public func displacement(at time: Double) -> Double {
        let t = max(0, time)
        let omega = angularFrequency
        let zeta = dampingRatio
        let x0 = initialDisplacement
        let v0 = initialVelocity
        if abs(zeta - 1.0) < 1e-6 {
            let c2 = v0 + omega * x0
            return exp(-omega * t) * (x0 + c2 * t)
        }
        if zeta < 1.0 {
            let omegaD = omega * sqrt(1 - zeta * zeta)
            let b = (v0 + zeta * omega * x0) / omegaD
            return exp(-zeta * omega * t) * (x0 * cos(omegaD * t) + b * sin(omegaD * t))
        }
        let root = omega * sqrt(zeta * zeta - 1)
        let r1 = -zeta * omega + root
        let r2 = -zeta * omega - root
        let c1 = (v0 - r2 * x0) / (r1 - r2)
        let c2 = x0 - c1
        return c1 * exp(r1 * t) + c2 * exp(r2 * t)
    }

    public func settlingDuration(threshold: Double = 0.25) -> Double {
        let eps = max(1e-5, threshold)
        guard abs(initialDisplacement) > eps || abs(initialVelocity) > eps else { return 0 }
        let ceiling = max(response * 8, 4.0)
        return findSettlingTime(low: 0, high: ceiling, threshold: eps, iteration: 0)
    }

    public func offsetBy(_ delta: Double) -> Self {
        Self(
            value: (target + initialDisplacement) + delta,
            target: target + delta,
            velocity: initialVelocity,
            response: response,
            dampingRatio: dampingRatio,
        )
    }

    // --- [SETTLING_SOLVER]

    private func isSettled(at time: Double, threshold: Double) -> Bool {
        abs(displacement(at: time)) <= threshold && abs(velocity(at: time)) <= threshold * angularFrequency
    }

    private func findSettlingTime(low: Double, high: Double, threshold: Double, iteration: Int) -> Double {
        guard iteration < 32, high - low > 1e-4 else { return high }
        let mid = (low + high) / 2
        let tailSamples = 4
        let windowSettled = (0..<tailSamples).allSatisfy { step in
            let sampleT = mid + Double(step) * (response * 0.125)
            return isSettled(at: sampleT, threshold: threshold)
        }
        return windowSettled
            ? findSettlingTime(low: low, high: mid, threshold: threshold, iteration: iteration + 1)
            : findSettlingTime(low: mid, high: high, threshold: threshold, iteration: iteration + 1)
    }
}

public struct DecelerationCurve: Hashable, Codable, Sendable {
    // --- [PROPERTIES]

    public let initialValue: Double
    public let initialVelocity: Double
    public let decelerationRate: Double

    public init(initialValue: Double, initialVelocity: Double, decelerationRate: Double = 0.998) {
        self.initialValue = initialValue
        self.initialVelocity = initialVelocity
        self.decelerationRate = min(max(0.9, decelerationRate), 0.9999)
    }

    // --- [KINEMATICS]

    private var decayCoefficient: Double {
        -1000 * log(decelerationRate)
    }

    public var restingValue: Double {
        initialValue + initialVelocity / decayCoefficient
    }

    public func value(at time: Double) -> Double {
        let t = max(0, time)
        let k = decayCoefficient
        return initialValue + (initialVelocity / k) * (1 - exp(-k * t))
    }

    public func velocity(at time: Double) -> Double {
        initialVelocity * exp(-decayCoefficient * max(0, time))
    }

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

    // --- [CONSTANTS]

    public static let easeOut = Self(p1x: 0.0, p1y: 0.0, p2x: 0.58, p2y: 1.0)
    public static let easeInOut = Self(p1x: 0.42, p1y: 0.0, p2x: 0.58, p2y: 1.0)
    public static let linear = Self(p1x: 0.0, p1y: 0.0, p2x: 1.0, p2y: 1.0)

    // --- [INITIALIZATION]

    public init(p1x: Double, p1y: Double, p2x: Double, p2y: Double) {
        self.p1x = min(max(0, p1x), 1)
        self.p1y = p1y
        self.p2x = min(max(0, p2x), 1)
        self.p2y = p2y
    }

    // --- [EVALUATION]

    public func value(atProgress progress: Double) -> Double {
        let x = min(max(0, progress), 1)
        let t = solveT(forX: x, guess: x, iteration: 0)
        return sampleY(at: t)
    }

    // --- [BEZIER_SOLVER]

    private func sampleX(at t: Double) -> Double {
        let inv = 1 - t
        return 3 * inv * inv * t * p1x + 3 * inv * t * t * p2x + t * t * t
    }

    private func sampleDerivativeX(at t: Double) -> Double {
        let inv = 1 - t
        return 3 * inv * inv * p1x + 6 * inv * t * (p2x - p1x) + 3 * t * t * (1 - p2x)
    }

    private func sampleY(at t: Double) -> Double {
        let inv = 1 - t
        return 3 * inv * inv * t * p1y + 3 * inv * t * t * p2y + t * t * t
    }

    private func solveT(forX x: Double, guess: Double, iteration: Int) -> Double {
        guard iteration < 8 else { return min(max(0, guess), 1) }
        let error = sampleX(at: guess) - x
        guard abs(error) > 1e-6 else { return guess }
        let slope = sampleDerivativeX(at: guess)
        guard abs(slope) > 1e-6 else { return guess }
        let next = min(max(0, guess - error / slope), 1)
        return solveT(forX: x, guess: next, iteration: iteration + 1)
    }
}

public struct SwipeVelocityTracker: Hashable, Sendable {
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

    public init(samples: [Sample] = [], windowDuration: Double = 0.08) {
        self.samples = samples
        self.windowDuration = max(0.01, windowDuration)
    }

    public func recording(position: Double, at time: Double) -> Self {
        let cutoff = time - windowDuration
        let retained = samples.filter { sample in sample.time >= cutoff } + [Sample(position: position, time: time)]
        return Self(samples: retained, windowDuration: windowDuration)
    }

    public var estimatedVelocity: Double {
        guard let first = samples.first, let last = samples.last else { return 0 }
        let dt = last.time - first.time
        guard dt > 1e-5 else { return 0 }
        return (last.position - first.position) / dt
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum StripOverscroll: Sendable {
    public static func rubberBand(offset: Double, within range: ClosedRange<Double>, limit: Double = 120, factor: Double = 0.55) -> Double {
        if offset < range.lowerBound {
            let excess = range.lowerBound - offset
            return range.lowerBound - damped(excess, limit: limit, factor: factor)
        }
        if offset > range.upperBound {
            let excess = offset - range.upperBound
            return range.upperBound + damped(excess, limit: limit, factor: factor)
        }
        return offset
    }

    private static func damped(_ distance: Double, limit: Double, factor: Double) -> Double {
        (distance * factor * limit) / (distance * factor + limit)
    }
}
