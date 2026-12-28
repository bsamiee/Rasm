internal import Algorithms
internal import CoreMedia
internal import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct ImageTimeline: Equatable, Sendable {
    static let ticksPerSecond: CMTimeScale = 360_000

    public let start: Duration
    public let span: Duration
    public let count: Int
    public let loops: Bool
    private let interval: Duration
    private let marks: [Duration]?

    public static func range(_ range: Range<Duration>, framesPerSecond: Double = 30) -> Self {
        let interval = interval(framesPerSecond)
        let count = count(of: interval, in: range.upperBound - range.lowerBound)
        return Self(start: range.lowerBound, span: interval * count, count: count, loops: false, interval: interval, marks: nil)
    }

    public static func loop(_ period: Duration, from start: Duration? = nil, framesPerSecond: Double = 30) -> Self {
        let interval = interval(framesPerSecond)
        return Self(start: start ?? period, span: period, count: count(of: interval, in: period), loops: true, interval: interval, marks: nil)
    }

    public static func still(at time: Duration = .zero, lasting span: Duration = .seconds(1)) -> Self {
        Self(start: time, span: span, count: span > .zero ? 1 : 0, loops: false, interval: span, marks: nil)
    }

    public static func frames(at times: [Duration], until end: Duration) -> Self {
        let start = times.first ?? .zero
        let marks = (times + [end]).map { time in time - start }
        return Self(start: start, span: end - start, count: zip(marks, marks.dropFirst()).allSatisfy(<) ? times.count : 0, loops: false, interval: .zero, marks: marks)
    }

    public var framesPerSecond: Double { count > 0 ? Double(count) / (mark(count) / .seconds(1)) : 0 }

    public func time(of index: Int) -> Duration { loops && count > 0 ? start + span * index / count : start + mark(index) }

    var times: [Duration] { (0..<count).map(time(of:)) }

    func index(at time: Duration) -> Int { max(0, (0..<count).partitioningIndex { index in self.time(of: index) > time } - 1) }

    private func mark(_ index: Int) -> Duration { marks.map { marks in marks[index] } ?? interval * index }

    // --- [FILES]

    func shown(_ index: Int) -> CMTime {
        CMTime(value: Int64((mark(index) / .seconds(1) * Double(Self.ticksPerSecond)).rounded()), timescale: Self.ticksPerSecond)
    }

    var drawn: Range<Duration> {
        let first = loops && span > .zero ? Duration(attoseconds: start.attoseconds % span.attoseconds) : start
        return first..<first + span
    }

    func requireFrames() throws(RenderingError) {
        try RenderingError.require(
            count > 0, .invalid, at: "timeline", stating: "The timeline holds no frame. Its span and its frames per second have to be above 0, and stated times have to rise up to its end")
    }

    // --- [RATES]

    private static func count(of interval: Duration, in span: Duration) -> Int {
        let steps: Double = max(1, (span / interval).rounded())
        return interval > .zero && span > .zero ? Int(exactly: steps) ?? 0 : 0
    }

    private static func interval(_ perSecond: Double) -> Duration {
        let nominal = (perSecond * 1.001).rounded()
        let distance: Double = abs(perSecond * 1.001 - nominal)
        return switch (perSecond.isFinite && perSecond > 0, nominal > 0 && distance < 2e-4 * nominal) {
        case (true, true): Duration.seconds(1_001) / (nominal * 1_000)
        case (true, false): Duration.seconds(1) / perSecond
        case (false, _): .zero
        }
    }
}
