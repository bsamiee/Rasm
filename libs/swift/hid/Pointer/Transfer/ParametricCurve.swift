internal import Algorithms
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct ParametricCurve: Equatable, Sendable {
    public enum Term: Int, CaseIterable, Sendable {
        case linear
        case parabolic
        case cubic
        case quartic
        case knee
        case rollOff

        fileprivate var isTransition: Bool { rawValue >= Self.knee.rawValue }
    }

    let terms: SIMD8<Double>

    public init(linear: Double = 0, parabolic: Double = 0, cubic: Double = 0, quartic: Double = 0, knee: Double = 0, rollOff: Double = 0) throws(PointerError) {
        try self.init(SIMD8(linear, parabolic, cubic, quartic, knee, rollOff, 0, 0))
    }

    init(_ terms: SIMD8<Double>, row: Int? = nil) throws(PointerError) {
        let (knee, rollOff) = (terms[Term.knee.rawValue], terms[Term.rollOff.rawValue])
        let isOrdered = knee == 0 || rollOff == 0 || knee <= rollOff
        let fault = Term.allCases.first { term in !(term.isTransition ? Range.nonnegative : Range.finite).contains(terms[term.rawValue]) } ?? (isOrdered ? nil : .rollOff)
        try PointerError.require(fault == nil && terms.lowHalf != .zero, .malformedCurve(row: row, fault))
        self.terms = terms
    }

    public init(interpolating series: [(index: Double, parameters: Self)], at index: Double) throws(PointerError) {
        try Range.finite.check(index)
        let misplaced = series.indices.first { row in !series[row].index.isFinite || row > 0 && series[row].index <= series[row - 1].index }
        try PointerError.require(!series.isEmpty && misplaced == nil, .malformedCurve(row: misplaced, nil))
        let position = series.partitioningIndex { row in row.index >= index }
        let (lower, upper) = (series[max(position - 1, 0)], series[min(position, series.count - 1)])
        let fraction = lower.index < upper.index ? (index - lower.index) / (upper.index - lower.index) : 0
        try self.init(lower.parameters.terms + (upper.parameters.terms - lower.parameters.terms) * fraction)
    }

    public subscript(term: Term) -> Double { terms[term.rawValue] }

    func transition(_ term: Term) -> Double? { self[term] > 0 ? self[term] : nil }

    func replacing(_ term: Term, with value: Double) throws(PointerError) -> Self {
        var terms = terms
        terms[term.rawValue] = value
        return try Self(terms)
    }

    public func encoded() throws(PointerError) -> Self {
        let words = (terms * Double.fixedPointScale).rounded(.toNearestOrAwayFromZero)
        let collides = self[.knee] != self[.rollOff] && words[Term.knee.rawValue] == words[Term.rollOff.rawValue]
        let lost = Term.allCases.first { term in self[term].fixedPointWord == nil || term.isTransition && self[term] != 0 && words[term.rawValue] == 0 } ?? (collides ? .rollOff : nil)
        try lost.map { term in PointerError.unrepresentable(self[term]) }?.raise()
        try PointerError.require(words.lowHalf != .zero, .unrepresentable(self[.linear]))
        return try Self(words / Double.fixedPointScale)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Double {
    static var fixedPointScale: Self { 65_536 }

    var fixedPointWord: Int32? { Int32(exactly: (self * Self.fixedPointScale).rounded(.toNearestOrAwayFromZero)) }
}
