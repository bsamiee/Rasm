internal import CoreMedia

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageTimeline: Equatable, Sendable {
    public let start: Duration
    public let span: Duration
    public let count: Int
    public let loops: Bool
    let interval: CMTime

    public static func range(_ range: Range<Duration>, framesPerSecond: Double = 30) -> Self {
        let (interval, frame) = CMTime.frame(framesPerSecond)
        let count = Self.count(of: frame, in: range.upperBound - range.lowerBound)
        return Self(start: range.lowerBound, span: frame * count, count: count, loops: false, interval: interval)
    }

    public static func loop(_ period: Duration, from start: Duration? = nil, framesPerSecond: Double = 30) -> Self {
        let (interval, frame) = CMTime.frame(framesPerSecond)
        return Self(start: start ?? period, span: period, count: Self.count(of: frame, in: period), loops: true, interval: interval)
    }

    public static func still(at time: Duration = .zero, lasting span: Duration = .seconds(1)) -> Self {
        Self(start: time, span: span, count: span > .zero ? 1 : 0, loops: false, interval: CMTime(seconds: span / .seconds(1), preferredTimescale: 600))
    }

    private static func count(of frame: Duration, in span: Duration) -> Int { frame > .zero && span > .zero ? Int(exactly: max(1, (span / frame).rounded())) ?? 0 : 0 }

    public func time(of index: Int) -> Duration { count > 0 ? start + span * index / count : start }

    func shown(_ index: Int) -> CMTime { CMTime(value: Int64(index) * interval.value, timescale: interval.timescale) }

    var firstPass: Duration { loops && span > .zero ? Duration(attoseconds: start.attoseconds % span.attoseconds) : start }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CMTime {
    fileprivate static func frame(_ perSecond: Double) -> (interval: Self, length: Duration) {
        let nominal = (perSecond * 1.001).rounded()
        let isBroadcast = abs(perSecond * 1.001 - nominal) < 2e-4 * nominal
        let interval =
            switch CMTimeScale(exactly: (isBroadcast ? nominal : perSecond) * 1_000).map({ scale in (scale, isBroadcast ? 1_001 : 1_000) }) {
            case (let scale, let value)? where scale > 0: Self(value: CMTimeValue(value), timescale: scale)
            default: Self.zero
            }
        return (interval, .seconds(1) * interval.value / interval.timescale)
    }
}
