internal import Algorithms
internal import CoreMedia
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageTimeline: Equatable, Sendable {
    fileprivate struct Interval: Equatable, Sendable {
        let parts: Int128
        var perSecond: Int128 = Duration.seconds(1).attoseconds

        func offset(_ index: Int) -> Duration {
            let (seconds, rest) = (parts * Int128(index)).quotientAndRemainder(dividingBy: perSecond)
            let second = Duration.seconds(1).attoseconds
            return Duration(attoseconds: seconds * second + rest * second / perSecond)
        }
    }

    static let ticksPerSecond: CMTimeScale = 360_000

    public let start: Duration
    public let span: Duration
    public let count: Int
    private enum Cadence: Equatable, Sendable {
        case fixed(Interval)
        case loop(Interval)
        case variable([Duration])
    }

    private let cadence: Cadence

    public var loops: Bool {
        switch cadence {
        case .loop: true
        case .fixed, .variable: false
        }
    }

    public var framesPerSecond: Double { count > 0 ? Double(count) / (mark(count) / .seconds(1)) : 0 }

    public static func range(_ range: Range<Duration>, framesPerSecond: Double = 30) -> Self {
        let interval = Interval(framesPerSecond: framesPerSecond)
        let count = count(of: interval, in: range.upperBound - range.lowerBound)
        return Self(start: range.lowerBound, span: interval.offset(count), count: count, cadence: .fixed(interval))
    }

    public static func loop(_ period: Duration, from start: Duration? = nil, framesPerSecond: Double = 30) -> Self {
        let interval = Interval(framesPerSecond: framesPerSecond)
        return Self(start: start ?? period, span: period, count: count(of: interval, in: period), cadence: .loop(interval))
    }

    public static func still(at time: Duration = .zero, lasting span: Duration = .seconds(1)) -> Self {
        Self(start: time, span: span, count: span > .zero && ticks(span) != nil ? 1 : 0, cadence: .fixed(Interval(parts: span.attoseconds)))
    }

    public static func frames(at times: [Duration], until end: Duration) -> Self {
        let start = times.first ?? .zero
        let rises = times.last.map { last in last < end && times.adjacentPairs().allSatisfy(<) } ?? false
        return Self(start: start, span: end - start, count: rises ? times.count : 0, cadence: .variable(times))
    }

    private static func count(of interval: Interval, in span: Duration) -> Int {
        let step = interval.offset(1)
        return step > .zero && span > .zero && ticks(span) != nil ? Int(exactly: max(1, (span / step).rounded())) ?? 0 : 0
    }

    private static func ticks(_ offset: Duration) -> Int64? {
        let second = Duration.seconds(1).attoseconds
        let (seconds, rest) = offset.attoseconds.quotientAndRemainder(dividingBy: second)
        return Int64(exactly: seconds * Int128(ticksPerSecond) + (rest * Int128(ticksPerSecond) + second / 2) / second)
    }

    // --- [FRAMES]

    var times: [Duration] {
        switch cadence {
        case .variable(let times) where count > 0: times
        default: (0..<count).map(time(of:))
        }
    }

    public func time(of index: Int) -> Duration {
        switch cadence {
        case .variable(let times): return index == times.count ? start + span : times[index]
        case .fixed(let interval): return start + interval.offset(index)
        case .loop:
            let steps = Int128(max(count, 1))
            let (share, rest) = span.attoseconds.quotientAndRemainder(dividingBy: steps)
            return start + Duration(attoseconds: share * Int128(index) + rest * Int128(index) / steps)
        }
    }

    public func index(at time: Duration, strictly: Bool = false) -> Int { max(0, boundary(at: time, including: strictly) - 1) }

    func boundary(at time: Duration, including: Bool) -> Int {
        func passed(_ mark: Duration) -> Bool { including ? mark >= time : mark > time }
        return switch cadence {
        case .variable(let times) where count > 0: times.partitioningIndex(where: passed)
        default: (0..<count).partitioningIndex { index in passed(self.time(of: index)) }
        }
    }

    private func mark(_ index: Int) -> Duration {
        switch cadence {
        case .variable: time(of: index) - start
        case .fixed(let interval), .loop(let interval): interval.offset(index)
        }
    }

    // --- [FILES]

    var drawn: Range<Duration> {
        let period = span.attoseconds
        let first = loops && period > 0 ? Duration(attoseconds: (start.attoseconds % period + period) % period) : start
        return first..<first + span
    }

    func shown(_ index: Int) -> CMTime { Self.ticks(mark(index)).map { ticks in CMTime(value: ticks, timescale: Self.ticksPerSecond) } ?? .invalid }

    func requireFrames() throws(RenderingError) {
        try RenderingError.require(
            count > 0, .invalid, at: "timeline", stating: "The timeline holds no frame. Its span and its frames per second have to be above 0, and stated times have to rise up to its end")
    }

    func requireWritable() throws(RenderingError) {
        try requireFrames()
        let ticks = (0...count).lazy.map { index -> Int64 in Self.ticks(mark(index)) ?? 0 }
        let rises =
            switch cadence {
            case .fixed, .loop: (ticks.last ?? 0) >= Int64(count)
            case .variable: ticks.adjacentPairs().allSatisfy { first, second in first < second }
            }
        try RenderingError.require(rises, .invalid, at: "timeline", stating: "A file marks time in steps of 1/\(Self.ticksPerSecond) of a second, and 2 of these frames share one")
    }
}

extension ImageTimeline.Interval {
    fileprivate init(framesPerSecond: Double) {
        let (nominal, whole) = ((framesPerSecond * 1.001).rounded(), framesPerSecond.rounded())
        let isWritable = (1..<Double(Int64.max)).contains(Double(ImageTimeline.ticksPerSecond) / framesPerSecond)
        let isBroadcast = abs(framesPerSecond * 1.001 - nominal) < 2e-4 * nominal
        self =
            !isWritable
            ? Self(parts: 0)
            : whole == framesPerSecond
                ? Self(parts: 1, perSecond: Int128(whole)) : isBroadcast ? Self(parts: 1_001, perSecond: Int128(nominal) * 1_000) : Self(parts: (Duration.seconds(1) / framesPerSecond).attoseconds)
    }
}
