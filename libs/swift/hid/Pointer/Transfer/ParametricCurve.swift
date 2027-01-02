internal import Algorithms
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParametricCurve: Codable, Equatable, Sendable {
    public enum Term: Int, CaseIterable, Codable, Sendable {
        case linear
        case parabolic
        case cubic
        case quartic
        case knee
        case rollOff
        case cubicRoot
        case quarticRoot

        fileprivate var isTransition: Bool { rawValue >= Self.knee.rawValue }
    }

    private(set) var terms: SIMD8<Double>
    var gains: SIMD4<Double> { terms.lowHalf }

    public init(
        linear: Double = 0, parabolic: Double = 0, cubic: Double = 0, quartic: Double = 0, knee: Double = 0, rollOff: Double = 0, cubicRoot: Double = 0, quarticRoot: Double = 0
    ) throws(PointerError) { try self.init(SIMD8(linear, parabolic, cubic, quartic, knee, rollOff, cubicRoot, quarticRoot)) }

    public init(from decoder: any Decoder) throws(any Error) { try self.init(decoder.singleValueContainer().decode(SIMD8<Double>.self)) }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var field = encoder.singleValueContainer()
        try field.encode(terms)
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
        let fault = Term.allCases.first { term in
            let value = terms[term.rawValue]
            let prior = Term.knee.rawValue..<max(Term.knee.rawValue, term.rawValue)
            return !value.isFinite || term.isTransition && (value < 0 || value > 0 && prior.contains { terms[$0] > value })
        }
        try PointerError.require(fault == nil && terms.lowHalf != .zero, .malformedCurve(row: row, fault))
        self.terms = terms
    }

    public subscript(term: Term) -> Double { terms[term.rawValue] }

    public func encoded() throws(PointerError) -> Self { try Self(SIMD8<Double>(encodedWords()) / Double.fixedPointScale) }

    func encodedWords() throws(PointerError) -> SIMD8<Int32> {
        let values = terms
        let words = (values * Double.fixedPointScale).rounded(.toNearestOrAwayFromZero)
        let silent = words.lowHalf == .zero
        let lost = Term.allCases.first { term in
            let word = words[term.rawValue]
            let prior = Term.knee.rawValue..<max(Term.knee.rawValue, term.rawValue)
            let collision = prior.contains { words[$0] == word && values[$0] != values[term.rawValue] }
            return Int32(exactly: word) == nil || values[term.rawValue] != 0 && (term.isTransition ? word == 0 || collision : silent)
        }
        try lost.map { PointerError.unrepresentable(values[$0.rawValue]) }?.raise()
        return SIMD8<Int32>(words, rounding: .towardZero)
    }

    func transition(_ term: Term) -> Double? { self[term] > 0 ? self[term] : nil }

    func tuning(_ term: Term, to word: Int32) -> Self? {
        switch term {
        case .linear, .parabolic, .cubic, .quartic:
            var result = self
            result.terms[term.rawValue] = Double(word) / Double.fixedPointScale
            return result.gains == .zero ? nil : result
        case .knee, .rollOff, .cubicRoot, .quarticRoot: return nil
        }
    }

    public func replacing(_ term: Term, with value: Double) throws(PointerError) -> Self {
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
