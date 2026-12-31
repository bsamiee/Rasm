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
    public let loops: Bool
    private let interval: Interval
    private let marks: [Duration]?

    public static func range(_ range: Range<Duration>, framesPerSecond: Double = 30) -> Self {
        let interval = Interval(framesPerSecond: framesPerSecond)
        let count = count(of: interval, in: range.upperBound - range.lowerBound)
        return Self(start: range.lowerBound, span: interval.offset(count), count: count, loops: false, interval: interval, marks: nil)
    }

    public static func loop(_ period: Duration, from start: Duration? = nil, framesPerSecond: Double = 30) -> Self {
        let interval = Interval(framesPerSecond: framesPerSecond)
        return Self(start: start ?? period, span: period, count: count(of: interval, in: period), loops: true, interval: interval, marks: nil)
    }

    public static func still(at time: Duration = .zero, lasting span: Duration = .seconds(1)) -> Self {
        Self(start: time, span: span, count: span > .zero && ticks(span) != nil ? 1 : 0, loops: false, interval: Interval(parts: span.attoseconds), marks: nil)
    }

    public static func frames(at times: [Duration], until end: Duration) -> Self {
        let start = times.first ?? .zero
        let marks = (times + [end]).map { time in time - start }
        return Self(start: start, span: end - start, count: marks.adjacentPairs().allSatisfy(<) ? times.count : 0, loops: false, interval: Interval(parts: 0), marks: marks)
    }

    public var framesPerSecond: Double { count > 0 ? Double(count) / (mark(count) / .seconds(1)) : 0 }

    // --- [FRAMES]

    public func time(of index: Int) -> Duration {
        let (share, rest) = span.attoseconds.quotientAndRemainder(dividingBy: Int128(max(count, 1)))
        let even = Duration(attoseconds: share * Int128(index) + rest * Int128(index) / Int128(max(count, 1)))
        return start + (loops ? even : mark(index))
    }

    var times: [Duration] { (0..<count).map(time(of:)) }

    func index(at time: Duration, strictly: Bool = false) -> Int {
        let after = (0..<count).partitioningIndex { index in self.time(of: index) > time }
        let same = [after - 1, after].first { index in (0..<count).contains(index) && self.time(of: index).isNear(time) }
        return max(0, same.map { index in strictly ? index - 1 : index } ?? after - 1)
    }

    private func mark(_ index: Int) -> Duration { marks?[index] ?? interval.offset(index) }

    // --- [FILES]

    private static func ticks(_ offset: Duration) -> Int64? {
        let second = Duration.seconds(1).attoseconds
        let (seconds, rest) = offset.attoseconds.quotientAndRemainder(dividingBy: second)
        return Int64(exactly: seconds * Int128(ticksPerSecond) + (rest * Int128(ticksPerSecond) + second / 2) / second)
    }

    func shown(_ index: Int) -> CMTime { Self.ticks(mark(index)).map { ticks in CMTime(value: ticks, timescale: Self.ticksPerSecond) } ?? .invalid }

    var drawn: Range<Duration> {
        let period = span.attoseconds
        let first = loops && period > 0 ? Duration(attoseconds: (start.attoseconds % period + period) % period) : start
        return first..<first + span
    }

    func requireFrames() throws(RenderingError) {
        try RenderingError.require(
            count > 0, .invalid, at: "timeline", stating: "The timeline holds no frame. Its span and its frames per second have to be above 0, and stated times have to rise up to its end")
    }

    func requireWritable() throws(RenderingError) {
        try requireFrames()
        let rises = marks.map { marks in marks.map { mark in Self.ticks(mark) ?? 0 }.adjacentPairs().allSatisfy(<) } ?? ((Self.ticks(mark(count)) ?? 0) >= Int64(count))
        try RenderingError.require(rises, .invalid, at: "timeline", stating: "A file marks time in steps of 1/\(Self.ticksPerSecond) of a second, and 2 of these frames share one")
    }

    private static func count(of interval: Interval, in span: Duration) -> Int {
        let step = interval.offset(1)
        return step > .zero && span > .zero && ticks(span) != nil ? Int(exactly: max(1, (span / step).rounded())) ?? 0 : 0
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
                ? Self(parts: 1, perSecond: Int128(whole))
                : isBroadcast ? Self(parts: 1_001, perSecond: Int128(nominal) * 1_000) : Self(parts: (Duration.seconds(1) / framesPerSecond).attoseconds)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Duration {
    func isNear(_ other: Self) -> Bool {
        let (own, other) = (self / .seconds(1), other / .seconds(1))
        return abs(own - other) <= 4 * max(abs(own), abs(other), 1).ulp
    }
}
