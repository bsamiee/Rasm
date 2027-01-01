internal import Algorithms
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParametricCurve: Codable, Equatable, Sendable {
    public enum Term: Int, CaseIterable, Sendable {
        case linear
        case parabolic
        case cubic
        case quartic
        case knee
        case rollOff

        fileprivate var isTransition: Bool { self == .knee || self == .rollOff }
    }

    private(set) var gains: SIMD4<Double>
    private let knee: Double
    private let rollOff: Double

    var terms: SIMD8<Double> { SIMD8(lowHalf: gains, highHalf: SIMD4(knee, rollOff, 0, 0)) }

    public init(linear: Double = 0, parabolic: Double = 0, cubic: Double = 0, quartic: Double = 0, knee: Double = 0, rollOff: Double = 0) throws(PointerError) {
        try self.init(SIMD8(linear, parabolic, cubic, quartic, knee, rollOff, 0, 0))
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let gains: SIMD4<Double> = try fields.decode(forKey: .gains)
        try self.init(SIMD8(lowHalf: gains, highHalf: SIMD4(fields.decode(forKey: .knee), fields.decode(forKey: .rollOff), 0, 0)))
    }

    public init(interpolating series: [(index: Double, parameters: Self)], at index: Double) throws(PointerError) {
        try Range.finite.check(index)
        let misplaced = series.indices.first { row in !series[row].index.isFinite || row > 0 && series[row].index <= series[row - 1].index }
        try PointerError.require(!series.isEmpty && misplaced == nil, .malformedCurve(row: misplaced, nil))
        let position = series.partitioningIndex { row in row.index >= index }
        let (lower, upper) = (series[max(position - 1, 0)], series[min(position, series.count - 1)])
        switch index {
        case ...lower.index: self = lower.parameters
        case upper.index...: self = upper.parameters
        default:
            let span = upper.index - lower.index
            let fraction = span.isFinite ? (index - lower.index) / span : (index / 2 - lower.index / 2) / (upper.index / 2 - lower.index / 2)
            let (start, end) = (lower.parameters.terms, upper.parameters.terms)
            let change = end - start
            let overflow = (change .== Double.infinity) .| (change .== -Double.infinity)
            let values = start.addingProduct(change, fraction)
            self = try Self(values.replacing(with: start * (1 - fraction) + end * fraction, where: overflow))
        }
    }

    init(_ terms: SIMD8<Double>, row: Int? = nil) throws(PointerError) {
        let (knee, rollOff) = (terms[Term.knee.rawValue], terms[Term.rollOff.rawValue])
        let fault = Term.allCases.first { term in
            let value = terms[term.rawValue]
            return !value.isFinite || term.isTransition && value < 0 || term == .rollOff && value > 0 && value < knee
        }
        try PointerError.require(fault == nil && terms.lowHalf != .zero, .malformedCurve(row: row, fault))
        (gains, self.knee, self.rollOff) = (terms.lowHalf, knee, rollOff)
    }

    public subscript(term: Term) -> Double { terms[term.rawValue] }

    public func encoded() throws(PointerError) -> Self { try Self(SIMD8<Double>(encodedWords()) / Double.fixedPointScale) }

    func encodedWords() throws(PointerError) -> SIMD8<Int32> {
        let values = terms
        let words = (values * Double.fixedPointScale).rounded(.toNearestOrAwayFromZero)
        let silent = words.lowHalf == .zero
        let collides = knee != rollOff && words[Term.knee.rawValue] == words[Term.rollOff.rawValue]
        let lost =
            Term.allCases.first { term in
                let word = words[term.rawValue]
                return Int32(exactly: word) == nil || values[term.rawValue] != 0 && (term.isTransition ? word == 0 : silent)
            } ?? (collides ? .rollOff : nil)
        try lost.map { PointerError.unrepresentable(values[$0.rawValue]) }?.raise()
        return SIMD8<Int32>(words, rounding: .towardZero)
    }

    func transition(_ term: Term) -> Double? { self[term] > 0 ? self[term] : nil }

    func tuning(_ term: Term, to word: Int32) -> Self? {
        switch term {
        case .linear, .parabolic, .cubic, .quartic:
            var result = self
            result.gains[term.rawValue] = Double(word) / Double.fixedPointScale
            return result.gains == .zero ? nil : result
        case .knee, .rollOff: return nil
        }
    }

    func replacing(_ term: Term, with value: Double) throws(PointerError) -> Self {
        var terms = terms
        terms[term.rawValue] = value
        return try Self(terms)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Double {
    static var fixedPointScale: Self { Self(UInt16.max) + 1 }
    @usableFromInline static var fixedPointRange: ClosedRange<Self> { (Self(Int32.min) / fixedPointScale)...(Self(Int32.max) / fixedPointScale) }

    func fixedPoint(_ rule: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> Self { (self * Self.fixedPointScale).rounded(rule) / Self.fixedPointScale }

    var fixedPointWord: Int32? { Int32(exactly: (self * Self.fixedPointScale).rounded(.toNearestOrAwayFromZero)) }
}
