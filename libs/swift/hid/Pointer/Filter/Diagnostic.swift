internal import CasePathsCore
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

extension PointerFilter {
    struct Plugin: Equatable, Sendable {
        private enum Key: String {
            case acceleratorClass = "Class"
            case accelerationIndex = "AccelIndex"
            case algorithm = "Accelerator"
            case minimum = "PointerAccelerationMinimum"
            case multiplier = "Multiplier"
            case plugin
            case pointerAccelerator = "Pointer Accelerator"
            case pointerIndex = "PointerAccelerationValue"
            case rate = "Rate"
            case resolution = "Resolution"
            case scrollIndex = "ScrollAccelerationValue"
            case submitted = "Property"
        }

        private enum Name: String {
            case filter = "IOHIDPointerScrollFilter"
            case linear = "IOHIDSimpleAccelerator"
            case parametric = "IOHIDParametricAcceleration"
            case table = "IOHIDTableAcceleration"
        }

        struct Accelerator: Equatable, Sendable {
            let name: String?
            let resolution: Double?
            let rate: Double?
            let multiplier: Double?
            let algorithmName: String?
            let algorithm: Snapshot.Algorithm?
            let index: Double?
            let words: [ParametricCurve.Term: Value]

            fileprivate init(_ fields: [String: Value]) {
                let running = fields[Key.algorithm]?.dictionary
                name = fields[Key.acceleratorClass]?.string
                algorithmName = running?[Key.acceleratorClass]?.string
                algorithm =
                    switch (name.flatMap(Name.init(rawValue:)), algorithmName.flatMap(Name.init(rawValue:))) {
                    case (.linear?, _): .linear
                    case (_, .parametric?): .parametric
                    case (_, .table?): .table
                    default: nil
                    }
                (resolution, rate, multiplier) = (fields[Key.resolution]?.fixed, fields[Key.rate]?.fixed, fields[Key.multiplier]?.fixed)
                index = running?[Key.accelerationIndex]?.fixed
                words = ParametricCurve.Term.diagnosticKeys.compactMapValues { key in running?[key] }
            }
        }

        private let fields: [String: Value]

        init?(_ value: Value) {
            switch value {
            case .dictionary(let fields) where fields[Key.acceleratorClass]?.string == Name.filter.rawValue: self.fields = fields
            case .dictionary(let fields):
                switch fields[Key.plugin].flatMap(Self.init) {
                case let nested?: self = nested
                case nil: return nil
                }
            case .array(let records):
                switch records.lazy.compactMap(Self.init).first {
                case let nested?: self = nested
                case nil: return nil
                }
            default: return nil
            }
        }

        var submitted: [String: Value]? { fields[Key.submitted]?.dictionary }
        var minimum: Double? { fields[Key.minimum]?.fixed }

        func property(_ key: String) -> Observation { (submitted?[key] ?? fields[key]).map(Observation.value) ?? .unavailable(nil) }

        func selectedIndex(for subject: Subject) -> Double? { fields[subject == .tracking ? Key.pointerIndex : .scrollIndex]?.fixed }

        func accelerator(for subject: Subject, along axis: WheelEvent.Axis) -> Accelerator? {
            let name = subject == .tracking ? Key.pointerAccelerator.rawValue : "Scroll Accelerator ( axis: \(axis.keys.coordinate))"
            return fields[name]?.dictionary.map(Accelerator.init)
        }
    }
}

extension PointerFilter.Snapshot {
    public enum Algorithm: String, Codable, Sendable {
        case linear
        case parametric
        case table
    }

    public struct Diagnostic: Equatable, Sendable {
        public let submitted: [String: PointerFilter.Value]?
        public let selectedIndex: Double?
        private let accelerator: PointerFilter.Plugin.Accelerator?
        private let source: PointerFilter.Observation

        fileprivate init(_ plugin: PointerFilter.Plugin, for subject: PointerFilter.Subject, along axis: WheelEvent.Axis, source: PointerFilter.Observation) {
            (submitted, selectedIndex, accelerator) = (plugin.submitted, plugin.selectedIndex(for: subject), plugin.accelerator(for: subject, along: axis))
            self.source = source
        }

        public var acceleratorName: String? { accelerator?.name }
        public var resolution: Double? { accelerator?.resolution }
        public var rate: Double? { accelerator?.rate }
        public var multiplier: Double? { accelerator?.multiplier }
        public var algorithmName: String? { accelerator?.algorithmName }
        public var algorithm: Algorithm? { accelerator?.algorithm }
        public var index: Double? { accelerator?.index }
        public var terms: [ParametricCurve.Term: Double] { accelerator?.words.compactMapValues(\.fixed) ?? [:] }

        public var parameters: ParametricCurve? {
            get throws(PointerError) {
                try malformed?.raise()
                return switch (algorithm, selectedIndex ?? index) {
                case (.parametric, _) where isComplete: try ParametricCurve(coefficients: ParametricCurve.Term.allCases.map { terms[$0] ?? 0 })
                case (.parametric, let speed?) where lacksOnlyQuartic:
                    try source.rows.flatMap { rows throws(PointerError) in
                        let parameters = try ParametricCurve(interpolating: rows, at: speed)
                        return agrees(with: parameters) ? parameters : nil
                    }
                default: nil
                }
            }
        }

        fileprivate var malformed: PointerError? { accelerator?.words.first { _, word in word.fixed == nil }.map { term, _ in .malformedCurve(row: nil, term) } }
        private var core: ArraySlice<ParametricCurve.Term> { ParametricCurve.Term.allCases.prefix(through: ParametricCurve.Term.rollOff.rawValue) }
        fileprivate var isComplete: Bool { core.allSatisfy { terms[$0] != nil } }
        fileprivate var lacksOnlyQuartic: Bool { terms[.quartic] == nil && core.allSatisfy { $0 == .quartic || terms[$0] != nil } }

        fileprivate func reportsRoots(of curve: ParametricCurve) -> Bool { ParametricCurve.Term.allCases.dropFirst(core.count).allSatisfy { terms[$0] != nil || curve[$0] == 0 } }

        fileprivate func agrees(with parameters: ParametricCurve) -> Bool { terms.allSatisfy { term, value in value == parameters[term].serialized } }

        fileprivate func matches(_ speed: Double) throws(PointerError) -> Bool? {
            switch (selectedIndex, index) {
            case (nil, nil): nil
            case (let selected?, _) where selected != speed: false
            case (_?, let index?) where index != speed && algorithm == .parametric: try source.rows.map { rows in index == (rows[0].index...rows[rows.count - 1].index).clamping(speed).serialized }
            case (_, let value?): value == speed
            case (_?, nil): true
            }
        }
    }

    public func diagnostic(along axis: WheelEvent.Axis = .vertical) -> Diagnostic? { plugin.map { plugin in Diagnostic(plugin, for: subject, along: axis, source: source) } }

    // --- [CONFIRMATION]

    public func confirms(_ algorithm: Algorithm, at index: Double, along axis: WheelEvent.Axis = .vertical, parameters: ParametricCurve? = nil) throws(PointerError) -> Bool? {
        let word = try PointerError.require(index.fixedPointWord, or: .unrepresentable(index))
        let expected = word == 0 && algorithm == .linear ? minimum?.serialized : Double(word) / Double.fixedPointScale
        return try diagnostic(along: axis).flatMap { result throws(PointerError) in
            switch (result.algorithm, expected) {
            case (nil, _), (_, nil): return nil
            case (let running?, _) where running != algorithm: return false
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
        case .absent, .unavailable(nil), .value(.array([])): return result.agrees(with: parameters) ? (result.isComplete && result.reportsRoots(of: parameters) ? true : nil) : false
        case let registry:
            let rows = try PointerError.require(registry.rows, or: .malformedCurve(row: nil, nil))
            let installed = try ParametricCurve(interpolating: rows, at: index)
            let expected = try installed == parameters ? parameters : parameters.encoded()
            let matches = installed == expected && result.agrees(with: installed)
            let statesQuartic = registry.value?.array?.allSatisfy { row in row.dictionary?[ParametricCurve.Term.quartic.keys.property]?.word != nil } == true
            return (result.isComplete || result.lacksOnlyQuartic && statesQuartic) && result.reportsRoots(of: parameters) || !matches ? matches : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Double { fileprivate var serialized: Self { Swift.max(0, self).fixedPoint(.towardZero) } }

extension ParametricCurve.Term { fileprivate static let diagnosticKeys = Dictionary(uniqueKeysWithValues: allCases.map { term in (term, term.keys.diagnostic) }) }

extension [String: PointerFilter.Value] { fileprivate subscript<Property: RawRepresentable<String>>(key: Property) -> PointerFilter.Value? { self[key.rawValue] } }
