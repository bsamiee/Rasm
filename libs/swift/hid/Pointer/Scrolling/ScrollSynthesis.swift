internal import Darwin
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelSmoothing: Equatable, Sendable {
    public static let durations = Duration.zero...Duration.milliseconds(600)
    public static let easings = 1.0...5

    public let duration: Duration
    public let easing: Double

    public init(duration: Duration, easing: Double) throws(PointerError) {
        try Range.positive.check(easing)
        self.duration = try duration.forward
        self.easing = easing
    }

    public init(duration: Duration, midpointShare: Double) throws(PointerError) {
        try (Double.leastNonzeroMagnitude..<1).check(midpointShare)
        try self.init(duration: duration, easing: log1p(-midpointShare) / log(0.5))
    }

    public func fraction(at elapsed: Duration) -> Double {
        switch elapsed {
        case ..<Duration.zero: return 0
        case duration...: return 1
        case _ where easing == 1: return elapsed / duration
        default:
            let remaining = duration - elapsed
            let logarithm = elapsed < remaining ? log1p(-(elapsed / duration)) : log(remaining / duration)
            return -expm1(easing * logarithm)
        }
    }
}

public struct ScrollSynthesis: Equatable, Sendable {
    private struct Distance: Equatable, Sendable {
        var sum = SIMD3<Double>.zero
        var correction = SIMD3<Double>.zero

        var whole: SIMD3<Double> { (sum + correction).rounded(.towardZero) }

        var finite: Self {
            get throws(PointerError) {
                let total = sum + correction
                try PointerError.require(total.x.isFinite && total.y.isFinite && total.z.isFinite, .unsupportedDomain)
                return self
            }
        }

        func adding(_ points: SIMD3<Double>) -> Self {
            let total = sum + points
            let increment = total - sum
            let error = (sum - (total - increment)) + (points - increment)
            return Self(sum: total, correction: correction + error)
        }

        func withdrawing(from settled: Self) throws(PointerError) -> (points: SIMD3<Int64>, pending: Self) {
            let value = Self(sum: sum).adding(correction)
            func axis(_ amount: Double, _ error: Double) throws(PointerError) -> (points: Int64, extra: Double) {
                switch amount {
                case _ where amount.ulp < 1: return (Int64(amount), 0)
                case _ where abs(amount) <= Double(Int64.min).magnitude:
                    let extra = error.rounded(amount < 0 ? .up : .down)
                    return (try PointerError.require(Int64(exactly: Int128(amount) + Int128(extra)), or: .unrepresentable(amount)), extra)
                default: throw .unrepresentable(amount)
                }
            }
            let x = try axis(value.sum.x, value.correction.x)
            let y = try axis(value.sum.y, value.correction.y)
            let z = try axis(value.sum.z, value.correction.z)
            return (SIMD3(x.points, y.points, z.points), try settled.adding(-value.sum.rounded(.towardZero)).adding(-SIMD3(x.extra, y.extra, z.extra)).finite)
        }
    }

    private struct Impulse: Equatable, Sendable {
        let points: SIMD3<Double>
        let start: Duration
        let smoothing: WheelSmoothing

        func hasEnded(at timestamp: Duration) -> Bool { timestamp - start >= smoothing.duration }
    }

    private struct Momentum: Equatable, Sendable {
        let extent: SIMD3<Double>
        let start: Duration
        let timeConstant: Duration

        func distance(at timestamp: Duration) -> SIMD3<Double> { extent * -expm1(-((timestamp - start) / timeConstant)) }
    }

    public static let timeConstants = Duration.zero...Duration.seconds(2)

    private let capacity: Int
    private var impulses: ContiguousArray<Impulse> = []
    private var momentum: Momentum?
    private var balance = Distance()
    private var latest = Duration.zero

    public init(capacity: Int) throws(PointerError) {
        try PointerError.require(capacity > 0 && capacity < Int.max / MemoryLayout<Impulse>.stride, .invalidQuantity(Double(capacity)))
        self.capacity = capacity
        impulses.reserveCapacity(capacity)
    }

    public static func momentumShare(at elapsed: Duration, timeConstant: Duration) throws(PointerError) -> Double {
        let time = try elapsed.forward
        return try timeConstant.forward == .zero ? 0 : exp(-(time / timeConstant))
    }

    public static func timeConstant(slowingFrom start: Double, to end: Double, over elapsed: Duration) throws(PointerError) -> Duration {
        try Range.positive.check(start, end)
        try PointerError.require(start > end, .unsupportedDomain)
        return try elapsed.forward / log(start / end)
    }

    public var isIdle: Bool { impulses.isEmpty && momentum == nil && balance.whole == .zero }

    public mutating func receive(points: SIMD3<Double>, at timestamp: Duration, smoothing: WheelSmoothing? = nil) throws(PointerError) {
        let position = try position(at: timestamp)
        switch smoothing {
        case let smoothing? where smoothing.duration > .zero && points != .zero:
            try PointerError.require(points.x.isFinite && points.y.isFinite && points.z.isFinite, .unsupportedDomain)
            let impulse = Impulse(points: points, start: timestamp, smoothing: smoothing)
            switch impulses.count {
            case capacity:
                let index = try PointerError.require(impulses.firstIndex { impulse in impulse.hasEnded(at: timestamp) }, or: .capacity(capacity))
                balance = try position.adding(impulses[index].points).finite
                impulses[index] = impulse
            default:
                balance = position
                impulses.append(impulse)
            }
        default: balance = try position.adding(points).finite
        }
        momentum = nil
        latest = timestamp
    }

    public mutating func beginMomentum(velocity: SIMD3<Double>, at timestamp: Duration, timeConstant: Duration) throws(PointerError) {
        let position = try position(at: timestamp)
        let extent = try velocity * (timeConstant.forward / .seconds(1))
        let target = try position.adding(extent).finite
        let moving = extent != .zero && (!impulses.isEmpty || position.whole != .zero || target.whole != .zero)
        momentum = moving ? Momentum(extent: extent, start: timestamp, timeConstant: timeConstant) : nil
        balance = moving ? position : target
        latest = timestamp
    }

    public mutating func advance(to timestamp: Duration) throws(PointerError) -> SIMD3<Int64> {
        let position = try position(at: timestamp)
        let (settled, current) = impulses.reduce((settled: balance, current: position)) { distances, impulse in
            let elapsed = timestamp - impulse.start
            let settled = elapsed >= impulse.smoothing.duration ? distances.settled.adding(impulse.points) : distances.settled
            return (settled, distances.current.adding(impulse.points * impulse.smoothing.fraction(at: elapsed)))
        }
        let (points, pending) = try current.withdrawing(from: settled)
        impulses.removeAll { impulse in impulse.hasEnded(at: timestamp) }
        let finished =
            impulses.isEmpty
            ? momentum.flatMap { glide -> Distance? in
                let target = pending.adding(glide.extent)
                return target.whole == .zero ? target : nil
            } : nil
        balance = finished ?? pending
        momentum = finished == nil ? momentum : nil
        latest = timestamp
        return points
    }

    public mutating func cancel() {
        impulses.removeAll(keepingCapacity: true)
        momentum = nil
        balance = Distance()
        latest = .zero
    }

    private func position(at timestamp: Duration) throws(PointerError) -> Distance {
        _ = try (timestamp.forward - latest).forward
        return try momentum.map { balance.adding($0.distance(at: timestamp)) }?.finite ?? balance
    }
}
