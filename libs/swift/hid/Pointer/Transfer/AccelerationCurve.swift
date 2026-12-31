internal import Algorithms
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct AccelerationCurve: Equatable, Sendable {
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
        segments = chain(CollectionOfOne(SIMD2<Double>.zero), points).adjacentPairs().map { start, end in
            Segment(origin: start, coefficients: SIMD4((end.y - start.y) / (end.x - start.x), 0, 0, 0))
        }
        isTabulated = true
    }

    init(_ terms: SIMD8<Double>) {
        let (gains, knee, rollOff) = (terms.lowHalf, terms[ParametricCurve.Term.knee.rawValue], terms[ParametricCurve.Term.rollOff.rawValue])
        let polynomial = Segment(origin: .zero, coefficients: SIMD4(gains.x, pow(gains.y, 2), pow(gains.z, 3), pow(gains.w, 4)))
        let bend = polynomial.reading(at: knee)
        let tangent = knee > 0 ? Segment(origin: SIMD2(knee, bend.value), coefficients: SIMD4(bend.slope, 0, 0, 0)) : nil
        let top = (tangent ?? polynomial).reading(at: rollOff)
        let rate = tangent == nil ? top.slope : 2 * top.value * top.slope
        let root = rollOff > 0 ? Segment(origin: SIMD2(rollOff, top.value * top.value), coefficients: SIMD4(rate, 0, 0, 0), isRoot: true) : nil
        segments = [polynomial, tangent, root].compactMap(\.self)
        isTabulated = false
    }

    public static func table(_ table: AccelerationTable, index: Double) throws(PointerError) -> Self { Self(through: try table.points(at: index)) }

    public static func parametric(_ parameters: ParametricCurve) -> Self { Self(parameters.terms) }

    var tangentSlope: Double? { segments.dropFirst().first { segment in !segment.isRoot }?.coefficients.x }

    func callAsFunction(_ x: Double) -> Double {
        let segment = segments[max(segments.partitioningIndex { segment in segment.origin.x > x } - 1, 0)]
        let value = segment.reading(at: x).value
        return segment.isRoot ? value.squareRoot() : value
    }

    public static func selection(
        among indices: some Sequence<Double>, nearest target: Double, current: Double, by metric: Selection.Metric = .ratio, reading: (Double) throws(PointerError) -> Double
    ) throws(PointerError) -> Selection {
        let ranked = try indices.map { index throws(PointerError) in
            let selection = Selection(index: index, reading: try reading(index))
            let error = metric == .ratio ? log(selection.reading / target) : selection.reading - target
            return (selection: selection, rank: (abs(error), abs(index - current), index))
        }.filter { candidate in candidate.rank.0.isFinite }
        return try PointerError.require(ranked.min { left, right in left.rank < right.rank }?.selection, or: .infeasible)
    }
}
