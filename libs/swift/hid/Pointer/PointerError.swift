public import CasePaths
public import Concurrency
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError @TaggedCodable public enum PointerError: AggregateError, CancellableError, Hashable {
    public enum TableFault: Codable, Hashable, Sendable {
        case truncated
        case signature
        case empty
        case order
        case trailing
    }

    case cancelled

    case invalidQuantity(Double)
    case unrepresentable(Double)
    case missingInterval
    case reversedInterval(Duration)
    case missingDensity

    case malformedTable(offset: Int, TableFault)
    case malformedCurve(row: Int?, ParametricCurve.Term?)
    case unsupportedDomain
    case singular
    case infeasible

    case capacity(Int)
    case eventCreation

    case services
    case service(UInt64, matches: Int)
    case registry(Int32)
    case staleSnapshot
    case unresolvedDestination(PointerFilter.Subject)
    case conflict(PointerFilter.Address)
    case refused(PointerFilter.Address)
    case unconfirmed(PointerFilter.Address)
    case unrestorable(PointerFilter.Address)

    case aggregate([Self])
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Duration { var forward: Self { get throws(PointerError) { try PointerError.require(self >= .zero ? self : nil, or: .reversedInterval(self)) } } }

extension Double { var finite: Self { get throws(PointerError) { try PointerError.require(isFinite ? self : nil, or: .unsupportedDomain) } } }

extension Range<Double> {
    static var finite: Self { -Double.greatestFiniteMagnitude..<Double.infinity }
    static var nonnegative: Self { 0..<Double.infinity }
    static var positive: Self { Double.leastNonzeroMagnitude..<Double.infinity }

    func check(_ values: Double?...) throws(PointerError) { try values.lazy.compactMap(\.self).first { value in !contains(value) }.map(PointerError.invalidQuantity)?.raise() }
}

extension ClosedRange<Double> { func clamping(_ value: Double) -> Double { Swift.min(Swift.max(value, lowerBound), upperBound) } }
