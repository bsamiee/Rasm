internal import Darwin
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct ScrollSynthesis: Equatable, Sendable {
    private struct Distance: Equatable, Sendable {
        var sum = SIMD2<Double>.zero
        var correction = SIMD2<Double>.zero

        var whole: SIMD2<Double> { (sum + correction).rounded(.towardZero) }

        var finite: Self {
            get throws(PointerError) {
                let total = sum + correction
                try PointerError.require(total.x.isFinite && total.y.isFinite, .unsupportedDomain)
                return self
            }
        }

        func adding(_ points: SIMD2<Double>) -> Self {
            let total = sum + points
            let increment = total - sum
            let error = (sum - (total - increment)) + (points - increment)
            return Self(sum: total, correction: correction + error)
        }

        func withdrawing(from settled: Self) throws(PointerError) -> (points: SIMD2<Int64>, pending: Self) {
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
            return (SIMD2(x.points, y.points), try settled.adding(-value.sum.rounded(.towardZero)).adding(-SIMD2(x.extra, y.extra)).finite)
        }
    }

    private struct Impulse: Equatable, Sendable {
        let points: SIMD2<Double>
        let start: Duration
        let smoothing: WheelSmoothing

        func hasEnded(at timestamp: Duration) -> Bool { timestamp - start >= smoothing.duration }
    }

    private struct Momentum: Equatable, Sendable {
        static let decay = log(3.0)

        let extent: SIMD2<Double>
        let start: Duration
        let timeToOneThird: Duration

        static func exponent(at elapsed: Duration, timeToOneThird: Duration) -> Double { -decay * (elapsed / timeToOneThird) }

        func distance(at timestamp: Duration) -> SIMD2<Double> { extent * -expm1(Self.exponent(at: timestamp - start, timeToOneThird: timeToOneThird)) }
    }

    private let capacity: Int
    private var impulses: ContiguousArray<Impulse> = []
    private var momentum: Momentum?
    private var balance = Distance()
    private var latest = Duration.zero

    public init(capacity: Int) throws(PointerError) {
        try PointerError.require(capacity > 0 && capacity < Int.max / MemoryLayout<Impulse>.stride, .invalidQuantity(Double(capacity)))
        self.capacity = capacity
    }

    public static func normalizedSpeed(at elapsed: Duration, timeToOneThird: Duration) throws(PointerError) -> Double {
        let time = try elapsed.forward
        return try timeToOneThird.forward == .zero ? 0 : exp(Momentum.exponent(at: time, timeToOneThird: timeToOneThird))
    }

    public var isIdle: Bool { impulses.isEmpty && momentum == nil && balance.whole == .zero }

    public mutating func receive(points: SIMD2<Double>, at timestamp: Duration, smoothing: WheelSmoothing? = nil) throws(PointerError) {
        let position = try position(at: timestamp)
        switch smoothing {
        case let smoothing? where smoothing.duration > .zero && points != .zero:
            try PointerError.require(points.x.isFinite && points.y.isFinite, .unsupportedDomain)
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

    public mutating func beginMomentum(velocity: SIMD2<Double>, at timestamp: Duration, timeToOneThird: Duration) throws(PointerError) {
        let position = try position(at: timestamp)
        let extent = try velocity * ((timeToOneThird.forward / .seconds(1)) / Momentum.decay)
        let target = try position.adding(extent).finite
        let moving = extent != .zero && (!impulses.isEmpty || position.whole != .zero || target.whole != .zero)
        momentum = moving ? Momentum(extent: extent, start: timestamp, timeToOneThird: timeToOneThird) : nil
        balance = moving ? position : target
        latest = timestamp
    }

    public mutating func advance(to timestamp: Duration) throws(PointerError) -> SIMD2<Int64> {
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
