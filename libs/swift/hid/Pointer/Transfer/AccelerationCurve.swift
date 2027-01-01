internal import Algorithms
internal import Darwin
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct AccelerationCurve: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Scale: Equatable, Sendable {
        public var pointsPerInch: Double = 96
        public var frameRate: Double = 67
    }

    public struct Selection: Equatable, Sendable {
        public enum Metric: Sendable {
            case ratio
            case difference
        }

        public let index: Double
        public let reading: Double
    }

    private struct Segment: Equatable, Sendable {
        let origin: SIMD2<Double>
        let coefficients: SIMD4<Double>
        var isRoot = false

        func reading(at x: Double) -> (value: Double, slope: Double) {
            let distance = x - origin.x
            let powers = coefficients * SIMD4(1, distance, distance * distance, distance * distance * distance)
            return (origin.y + distance * powers.sum(), (powers * SIMD4<Double>(1, 2, 3, 4)).sum())
        }
    }

    private let segments: [Segment]
    let isTabulated: Bool

    init(through points: [SIMD2<Double>]) {
        segments = chain(CollectionOfOne(SIMD2<Double>.zero), points).adjacentPairs().map { start, end in Segment(origin: start, coefficients: SIMD4((end.y - start.y) / (end.x - start.x), 0, 0, 0)) }
        isTabulated = true
    }

    init(_ terms: SIMD8<Double>) {
        let (gains, knee, rollOff) = (terms.lowHalf, terms[ParametricCurve.Term.knee.rawValue], terms[ParametricCurve.Term.rollOff.rawValue])
        let square = gains * gains
        let polynomial = Segment(origin: .zero, coefficients: SIMD4(gains.x, square.y, square.z * gains.z, square.w * square.w))
        let bend = polynomial.reading(at: knee)
        let tangent = knee > 0 ? Segment(origin: SIMD2(knee, bend.value), coefficients: SIMD4(bend.slope, 0, 0, 0)) : nil
        let top = (tangent ?? polynomial).reading(at: rollOff)
        let rate = tangent == nil ? top.slope : 2 * top.value * top.slope
        let root = rollOff > 0 ? Segment(origin: SIMD2(rollOff, top.value * top.value), coefficients: SIMD4(rate, 0, 0, 0), isRoot: true) : nil
        segments = [polynomial, tangent, root].compactMap(\.self)
        isTabulated = false
    }

    var tangentSlope: Double? { segments.dropFirst().first { segment in !segment.isRoot }?.coefficients.x }

    public static func table(_ table: AccelerationTable, index: Double) throws(PointerError) -> Self { Self(through: try table.points(at: index)) }
    public static func parametric(_ parameters: ParametricCurve) -> Self { Self(parameters.terms) }

    public static func selection(
        among indices: some Sequence<Double>, nearest target: Double, current: Double, by metric: Selection.Metric = .ratio, reading: (Double) throws(PointerError) -> Double
    ) throws(PointerError) -> Selection {
        let candidates = try indices.map { index throws(PointerError) in Selection(index: index, reading: try reading(index)) }
        return try selection(among: candidates, nearest: target, current: current, by: metric)
    }

    static func selection(among candidates: some Sequence<Selection>, nearest target: Double, current: Double, by metric: Selection.Metric) throws(PointerError) -> Selection {
        func coordinate(_ value: Double) -> Double { metric == .ratio ? log(value) : value }
        let reference = coordinate(target)
        let ranked = candidates.lazy.map { selection in
            let error = coordinate(selection.reading) - reference
            return (selection: selection, rank: (abs(error), abs(selection.index - current), selection.index))
        }.filter { candidate in candidate.rank.0.isFinite }
        return try PointerError.require(ranked.min { left, right in left.rank < right.rank }?.selection, or: .infeasible)
    }

    func gain(at input: Double, scale: Double) -> Double { scale * self(input) / input }

    func callAsFunction(_ x: Double) -> Double {
        let segment = segments[max(segments.partitioningIndex { segment in segment.origin.x > x } - 1, 0)]
        let value = segment.reading(at: x).value
        return segment.isRoot ? value.squareRoot() : value
    }
}
