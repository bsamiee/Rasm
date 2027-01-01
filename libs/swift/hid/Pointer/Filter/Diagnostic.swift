internal import Algorithms
internal import CasePathsCore
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

extension PointerFilter.Snapshot {
    public enum Algorithm: Equatable, Sendable {
        case linear
        case parametric
        case table
    }

    public struct Diagnostic: Equatable, Sendable {
        public let submitted: [String: PointerFilter.Value]?
        public let selectedIndex: Double?
        public let accelerator: String?
        public let resolution: Double?
        public let rate: Double?
        public let multiplier: Double?
        public let algorithm: String?
        public let observed: Algorithm?
        public let index: Double?
        public let terms: [ParametricCurve.Term: Double]
        fileprivate let malformed: PointerError?
        fileprivate let source: PointerFilter.Observation

        public var parameters: ParametricCurve? {
            get throws(PointerError) {
                try malformed?.raise()
                return switch (observed, selectedIndex ?? index) {
                case (.parametric, _) where complete: try ParametricCurve(coefficients: ParametricCurve.Term.allCases.compactMap { terms[$0] })
                case (.parametric, let speed?) where lacksOnlyQuartic:
                    try source.rows.flatMap { rows throws(PointerError) in
                        let parameters = try ParametricCurve(interpolating: rows, at: speed)
                        return agrees(with: parameters) ? parameters : nil
                    }
                default: nil
                }
            }
        }

        fileprivate var complete: Bool { terms.count == ParametricCurve.Term.allCases.count }
        fileprivate var lacksOnlyQuartic: Bool { terms[.quartic] == nil && terms.count == ParametricCurve.Term.allCases.count - 1 }

        fileprivate func agrees(with parameters: ParametricCurve) -> Bool { terms.allSatisfy { term, value in value == parameters[term].serialized } }

        fileprivate func matches(_ speed: Double) throws(PointerError) -> Bool? {
            switch (selectedIndex, index) {
            case (nil, nil): nil
            case (let selected?, _) where selected != speed: false
            case (_?, let index?) where index != speed && observed == .parametric: try source.rows.map { rows in index == (rows[0].index...rows[rows.count - 1].index).clamping(speed).serialized }
            case (_, let value?): value == speed
            case (_?, nil): true
            }
        }
    }

    var selectedIndex: Double? { plugin?[subject == .tracking ? "PointerAccelerationValue" : "ScrollAccelerationValue"]?.fixed }

    func accelerator(along axis: Axis) -> [String: PointerFilter.Value]? { plugin?[subject == .tracking ? "Pointer Accelerator" : "Scroll Accelerator ( axis: \(axis.keys.coordinate))"]?.dictionary }

    public func diagnostic(along axis: Axis) -> Diagnostic? {
        plugin.map { fields in
            let accelerator = accelerator(along: axis)
            let algorithm = accelerator?["Accelerator"]?.dictionary
            let words = ParametricCurve.Term.diagnosticKeys.compactMapValues { algorithm?[$0] }
            let terms = words.compactMapValues(\.fixed)
            let invalid = ParametricCurve.Term.allCases.first { words[$0] != nil && terms[$0] == nil }
            return Diagnostic(
                submitted: fields["Property"]?.dictionary, selectedIndex: selectedIndex, accelerator: accelerator?["Class"]?.string, resolution: accelerator?["Resolution"]?.fixed,
                rate: accelerator?["Rate"]?.fixed, multiplier: accelerator?["Multiplier"]?.fixed, algorithm: algorithm?["Class"]?.string, observed: accelerator?.observed,
                index: algorithm?["AccelIndex"]?.fixed, terms: terms, malformed: invalid.map { .malformedCurve(row: nil, $0) }, source: source)
        }
    }

    public func confirms(_ algorithm: Algorithm, at index: Double, along axis: Axis = .vertical, parameters: ParametricCurve? = nil) throws(PointerError) -> Bool? {
        let word = try PointerError.require(index.fixedPointWord, or: .unrepresentable(index))
        let expected = word == 0 && algorithm == .linear ? minimum?.serialized : Double(word) / Double.fixedPointScale
        return try diagnostic(along: axis).flatMap { result throws(PointerError) in
            switch (result.observed, expected) {
            case (nil, _), (_, nil): return nil
            case (let observed?, _) where observed != algorithm: return false
            case (_, let speed?):
                return try result.matches(speed).flatMap { matches throws(PointerError) in
                    switch (algorithm, parameters) {
                    case _ where !matches: false
                    case (.parametric, let parameters?): try confirms(parameters, at: speed, in: result)
                    case (_, _?): false
                    case (.linear, nil): result.multiplier.map { $0 == speed }
                    default: true
                    }
                }
            }
        }
    }

    private func confirms(_ parameters: ParametricCurve, at index: Double, in result: Diagnostic) throws(PointerError) -> Bool? {
        try result.malformed?.raise()
        switch registryCurves {
        case .absent, .unavailable(nil), .value(.array([])): return result.agrees(with: parameters) ? (result.complete ? true : nil) : false
        case let registry:
            let rows = try PointerError.require(registry.rows, or: .malformedCurve(row: nil, nil))
            let installed = try ParametricCurve(interpolating: rows, at: index)
            let expected = try installed == parameters ? parameters : parameters.encoded()
            let matches = installed == expected && result.agrees(with: installed)
            let complete = result.complete || result.lacksOnlyQuartic && registry.value?.array?.allSatisfy { $0.dictionary?[ParametricCurve.Term.quartic.key]?.word != nil } == true
            return complete || !matches ? matches : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Double { fileprivate var serialized: Self { Swift.max(0, self).fixedPoint(.towardZero) } }

extension ParametricCurve.Term { fileprivate static let diagnosticKeys = Dictionary(uniqueKeysWithValues: allCases.map { ($0, String($0.key.dropFirst("HIDAccel".count))) }) }

extension Dictionary where Key == String, Value == PointerFilter.Value {
    var observed: PointerFilter.Snapshot.Algorithm? {
        switch (self["Class"]?.string, self["Accelerator"]?.dictionary?["Class"]?.string) {
        case ("IOHIDSimpleAccelerator", _): .linear
        case (_, "IOHIDParametricAcceleration"): .parametric
        case (_, "IOHIDTableAcceleration"): .table
        default: nil
        }
    }

    func property(_ key: String) -> PointerFilter.Observation { (self["Property"]?.dictionary?[key] ?? self[key]).map(PointerFilter.Observation.value) ?? .unavailable(nil) }
}

extension PointerFilter.Value {
    static let filterClass = "IOHIDPointerScrollFilter"

    var plugin: [String: Self]? {
        switch self {
        case .dictionary(let fields) where fields["Class"]?.string == Self.filterClass: fields
        case .dictionary(let fields): fields["plugin"]?.plugin
        case .array(let records): records.firstNonNil(\.plugin)
        default: nil
        }
    }
}
