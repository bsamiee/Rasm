internal import Darwin

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelSmoothing: Equatable, Sendable {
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
