internal import Algorithms
public import CasePaths
internal import Darwin
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct AccelerationCurve: Equatable, Sendable {
    @CasePathable @dynamicMemberLookup public enum Source: Codable, Equatable, Sendable {
        case table(AccelerationTable, index: Double)
        case parametric(ParametricCurve)
    }

    @MemberwiseInit(.public) public struct Scale: Codable, Equatable, Sendable {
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

    private struct Line: Equatable, Sendable {
        let x: Double
        let y: Double
        let slope: Double

        func callAsFunction(_ value: Double) -> Double { y.addingProduct(value - x, slope) }

        func gain(at input: Double) -> Double { (y / input).addingProduct((input - x) / input, slope) }

        func squareRoot(at input: Double) -> Double {
            let square = self(input)
            return square == .infinity ? gain(at: input).squareRoot() * input.squareRoot() : square.squareRoot()
        }
    }

    private struct Root: Equatable, Sendable {
        let line: Line
        let degree: Int

        init(_ tangent: Line, degree: Int, followsPolynomial: Bool) {
            let ordinate = pow(tangent.y, Double(degree - 1))
            let factor = followsPolynomial && degree == 2 ? 1 : Double(degree) * ordinate
            line = Line(x: tangent.x, y: ordinate * tangent.y, slope: factor * tangent.slope)
            self.degree = degree
        }

        func value(at input: Double) -> Double {
            switch degree {
            case 2: line.squareRoot(at: input)
            case 3: cbrt(line(input))
            default: line.squareRoot(at: input).squareRoot()
            }
        }

        func tangent(at input: Double) -> Line {
            let ordinate = value(at: input)
            return Line(x: input, y: ordinate, slope: line.slope / (Double(degree) * pow(ordinate, Double(degree - 1))))
        }
    }

    private enum Function: Equatable, Sendable {
        case table(AccelerationTable, AccelerationTable.Row)
        case parametric(ParametricCurve, tangent: Line?, roots: [Root])
    }

    private let function: Function

    public var source: Source {
        switch function {
        case .table(let table, let row): .table(table, index: row.index)
        case .parametric(let parameters, _, _): .parametric(parameters)
        }
    }

    var tangentSlope: Double? {
        switch function {
        case .table: nil
        case .parametric(_, let tangent, _): tangent?.slope
        }
    }

    public static func table(_ table: AccelerationTable, index: Double) throws(PointerError) -> Self { try Self(function: .table(table, .init(index: index, points: table.points(at: index)))) }

    public static func parametric(_ parameters: ParametricCurve) -> Self {
        func polynomial(at x: Double) -> Line {
            let gains = parameters.gains(at: x)
            return Line(x: x, y: x * gains.sum(), slope: (gains * SIMD4(1, 2, 3, 4)).sum())
        }
        let tangent = parameters.transition(.knee).map(polynomial)
        let transitions = ParametricCurve.Term.allCases.dropFirst(ParametricCurve.Term.rollOff.rawValue).lazy.compactMap { term in
            parameters.transition(term).map { speed in (degree: term.rawValue - ParametricCurve.Term.knee.rawValue + 1, speed: speed) }
        }
        let roots = transitions.reductions(Root?.none) { previous, transition in
            let speed = transition.speed
            let line = previous?.tangent(at: speed) ?? tangent.map { line in Line(x: speed, y: line(speed), slope: line.slope) } ?? polynomial(at: speed)
            return Root(line, degree: transition.degree, followsPolynomial: tangent == nil && previous == nil)
        }
        return Self(function: .parametric(parameters, tangent: tangent, roots: roots.compactMap(\.self)))
    }

    public static func selection(
        among indices: some Sequence<Double>, nearest target: Double, current: Double, by metric: Selection.Metric = .ratio, reading: (Double) throws(PointerError) -> Double
    ) throws(PointerError) -> Selection {
        let candidates = try indices.map { index throws(PointerError) in
            try Range.finite.check(index)
            return Selection(index: index, reading: try reading(index))
        }
        return try selection(among: candidates, nearest: target, current: current, by: metric)
    }

    static func selection(among candidates: some Sequence<Selection>, nearest target: Double, current: Double, by metric: Selection.Metric) throws(PointerError) -> Selection {
        try Range.finite.check(target, current)
        func closer(_ left: Double, _ right: Double, to reference: Double, by metric: Selection.Metric) -> Bool? {
            switch reference {
            case _ where left == right: return nil
            case ...min(left, right): return left < right
            case max(left, right)...: return left > right
            default:
                func distance(_ value: Double) -> Double {
                    let difference = abs(value - reference)
                    return metric == .difference ? difference : difference / min(value, reference)
                }
                let (a, b) = (distance(left), distance(right))
                switch (a, b) {
                case (.infinity, .infinity):
                    let middle = (log(left) + log(right)) / 2
                    return middle == log(reference) ? nil : (middle > log(reference)) == (left < right)
                default: return a == b ? nil : a < b
                }
            }
        }
        let eligible = candidates.lazy.filter { $0.reading.isFinite && (metric == .difference || target > 0 && $0.reading > 0) }
        let best = eligible.min { left, right in
            closer(left.reading, right.reading, to: target, by: metric) ?? closer(left.index, right.index, to: current, by: .difference) ?? (left.index < right.index)
        }
        return try PointerError.require(best, or: .infeasible)
    }

    func gain(at input: Double, scale: Double) -> Double { scale * value(at: input, normalized: true) }

    func callAsFunction(_ x: Double) -> Double { value(at: x, normalized: false) }

    private func value(at x: Double, normalized: Bool) -> Double {
        switch function {
        case .table(_, let row): row.ordinate(at: x, normalized: normalized)
        case .parametric(let parameters, let tangent, let roots):
            switch (roots.last { x > $0.line.x }, tangent) {
            case (let root?, _): root.value(at: x) / (normalized ? x : 1)
            case (nil, let line?) where x > line.x: normalized ? line.gain(at: x) : line(x)
            case (nil, _): parameters.gains(at: x).sum() * (normalized ? 1 : x)
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ParametricCurve {
    fileprivate func gains(at input: Double) -> SIMD4<Double> {
        let scaled = gains * input
        return SIMD4(gains.x, gains.y * scaled.y, gains.z * scaled.z * scaled.z, gains.w * scaled.w * scaled.w * scaled.w)
    }
}

extension AccelerationCurve: Codable {
    public init(from decoder: any Decoder) throws(any Error) {
        self =
            switch try Source(from: decoder) {
            case .table(let table, let index): try .table(table, index: index)
            case .parametric(let parameters): .parametric(parameters)
            }
    }

    public func encode(to encoder: any Encoder) throws(any Error) { try source.encode(to: encoder) }
}
