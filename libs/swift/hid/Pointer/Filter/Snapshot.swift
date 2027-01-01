internal import Algorithms
internal import CDarwin.HID
internal import CasePaths
internal import Encoding
internal import Foundation
internal import IOKit.hid
internal import IOKit.hidsystem

// --- [TYPES] ---------------------------------------------------------------------------

extension PointerFilter {
    public struct Snapshot: Equatable, Sendable {
        public enum Axis: CaseIterable, Sendable {
            case horizontal
            case vertical
            case depth

            var keys: (resolution: String, table: String, coordinate: String) {
                switch self {
                case .horizontal: (kIOHIDScrollResolutionXKey, kIOHIDScrollAccelerationTableXKey, "X")
                case .vertical: (kIOHIDScrollResolutionYKey, kIOHIDScrollAccelerationTableYKey, "Y")
                case .depth: (kIOHIDScrollResolutionZKey, kIOHIDScrollAccelerationTableZKey, "Z")
                }
            }
        }

        public let serviceID: UInt64
        public let subject: Subject
        private(set) var observations: [Address: Observation]
        public let diagnostic: Observation
        let plugin: [String: Value]?

        init(serviceID: UInt64, subject: Subject, observations: [Address: Observation], record: @autoclosure () -> Observation? = nil) {
            self.serviceID = serviceID
            self.subject = subject
            self.observations = observations
            let direct = observations[.service(kIOHIDServiceFilterDebugKey)] ?? .unavailable(nil)
            (diagnostic, plugin) = direct.filter(fallback: record())
        }

        public var userCurves: Observation { self[.service(subject.keys.userCurves)] }
        public var registryCurves: Observation { self[.registry(subject.keys.userCurves)] }
        public var destination: String? { property(subject.keys.type).value?.string }
        public var index: Double? { selection?.index ?? selectedIndex }

        public var minimum: Double? {
            switch (subject, property(kIOHIDPointerAccelerationMinimumKey)) {
            case (.tracking, .value(let value)) where value.word != 0: value.fixed
            case (.tracking, .absent), (.tracking, .unavailable(nil)), (.tracking, .value): plugin?["PointerAccelerationMinimum"]?.fixed ?? 0.1
            default: nil
            }
        }

        public var isLinear: Bool {
            subject == .tracking
                && (accelerator(along: .vertical)?.observed.map { $0 == .linear }
                    ?? ((selection?.key ?? destination) == subject[.mouse] && property(kIOHIDUseLinearScalingMouseAccelerationKey).value?.flag == true))
        }

        public var driverCurves: [(index: Double, parameters: ParametricCurve)]? { get throws(PointerError) { try driver.rows } }

        var selection: (key: String, index: Double)? { [destination, subject[.mouse], subject[.shared]].firstNonNil { name in name.flatMap { key in property(key).value?.fixed.map { (key, $0) } } } }

        private var driver: Observation {
            let primary = property(subject.keys.driverCurves)
            return subject == .tracking ? primary.or(property(kHIDTrackingAccelParametricCurvesKey)) : primary
        }

        var source: Observation {
            switch property(subject.keys.userCurves) {
            case .absent, .unavailable(nil), .value(.array([])): driver
            case let user: user
            }
        }

        public subscript(address: Address) -> Observation { observations[address] ?? .unavailable(nil) }

        func reading(_ address: Address) -> Observation {
            switch address {
            case .registry: self[address]
            case .service(let key): property(key)
            }
        }

        private func property(_ key: String) -> Observation { self[.service(key)].resolving(key, plugin: plugin) { self[.registry($0)] } }

        // --- [TRANSFERS]

        public func accelerationTable(along axis: Axis? = nil) throws(PointerError) -> AccelerationTable? { try table(along: axis).table }

        public func pointerTransfer(
            systemIndex: Double? = nil, accelerated: Bool = true, scale: AccelerationCurve.Scale = .init(), fallbackTable: AccelerationTable? = .hostDefault
        ) throws(PointerError) -> PointerTransfer? {
            try speed(for: .tracking, systemIndex: systemIndex).flatMap { speed throws(PointerError) in
                let running = accelerator(along: .vertical)
                let resolution = try property(subject.keys.resolution).quantity(\.fixed) ?? running?["Resolution"]?.fixed ?? 0
                let density = resolution == 0 ? 400 : resolution
                func linear() throws(PointerError) -> PointerTransfer {
                    let gain = try accelerated && speed != 0 ? speed : max(speed, PointerError.require(minimum, or: .unsupportedDomain))
                    let parameters = try ParametricCurve(linear: gain * density / scale.pointsPerInch)
                    return try PointerTransfer(.parametric(parameters), resolution: density, scale: scale)
                }
                let bypass = !accelerated || systemIndex == nil && isLinear
                return try bypass
                    ? linear()
                    : curve(at: speed, along: nil, system: systemIndex != nil, fallbackTable: fallbackTable).map { curve throws(PointerError) in
                        let rate = try property(subject.keys.reportRate).quantity(\.word).map(Double.init) ?? running?["Rate"]?.fixed ?? 0
                        let multiplier = try property(kIOHIDPointerAccelerationMultiplierKey).quantity(\.fixed) ?? 0
                        return try PointerTransfer(curve, resolution: density, reportRate: rate == 0 ? nil : rate, fixedMultiplier: multiplier == 0 ? 1 : multiplier, scale: scale)
                    }
            }
        }

        public func wheelTransfer(
            along axis: Axis, systemIndex: Double? = nil, scale: AccelerationCurve.Scale = .init(), linesPerUnit: Double? = nil, fallbackTable: AccelerationTable? = .hostDefault
        ) throws(PointerError) -> WheelTransfer? {
            try speed(for: .scrolling, systemIndex: systemIndex).flatMap { speed throws(PointerError) in
                let running = accelerator(along: axis)
                let resolution = try property(axis.keys.resolution).or(property(subject.keys.resolution)).quantity(\.fixed) ?? running?["Resolution"]?.fixed
                return try resolution.flatMap { resolution throws(PointerError) in
                    let rate = try property(subject.keys.reportRate).quantity(\.fixed) ?? running?["Rate"]?.fixed ?? 0
                    return try curve(at: speed, along: axis, system: systemIndex != nil, fallbackTable: fallbackTable).map { curve throws(PointerError) in
                        try WheelTransfer(curve, resolution: resolution, reportRate: rate == 0 ? scale.frameRate : rate, scale: scale, linesPerUnit: linesPerUnit)
                    }
                }
            }
        }

        private func speed(for target: Subject, systemIndex: Double?) throws(PointerError) -> Double? {
            switch (subject, systemIndex ?? index) {
            case (target, let speed?) where speed >= 0:
                let supported = try property(subject.keys.support).quantity(\.flag)
                let known = systemIndex == nil || plugin != nil || observations.values.contains { $0.is(\.value) }
                return supported != false && known ? speed : nil
            default: return nil
            }
        }

        private func table(along axis: Axis?) -> Observation {
            switch (subject, axis) {
            case (.scrolling, let axis?): property(axis.keys.table).or(property(subject.keys.table))
            default: property(subject.keys.table)
            }
        }

        private func curve(at index: Double, along axis: Axis?, system: Bool, fallbackTable: AccelerationTable?) throws(PointerError) -> AccelerationCurve? {
            let algorithm: Int64? =
                switch try property(subject.keys.algorithm).published {
                case .string("Default"), nil: Int64(kIOHIDAccelerationAlgorithmTypeDefault)
                case .string("Parametric"): Int64(kIOHIDAccelerationAlgorithmTypeParametric)
                case .string("Table"): Int64(kIOHIDAccelerationAlgorithmTypeTable)
                case let value?: value.word
                }
            func table() throws(PointerError) -> AccelerationCurve? {
                let selected = try accelerationTable(along: axis) ?? fallbackTable
                return try selected.map { table throws(PointerError) in try AccelerationCurve.table(table, index: index) }
            }
            return switch algorithm {
            case Int64(kIOHIDAccelerationAlgorithmTypeTable): try table()
            case Int64(kIOHIDAccelerationAlgorithmTypeDefault), Int64(kIOHIDAccelerationAlgorithmTypeParametric):
                switch try (system ? driver : source).rows {
                case let rows?: .parametric(try ParametricCurve(interpolating: rows, at: index))
                case nil: try algorithm == Int64(kIOHIDAccelerationAlgorithmTypeDefault) ? table() : nil
                }
            default: nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerFilter.Snapshot {
    init(serviceID: UInt64, subject: PointerFilter.Subject, record: @autoclosure () -> PointerFilter.Observation? = nil, reading: (PointerFilter.Address) -> PointerFilter.Observation) {
        let routes = subject.properties.flatMap { key -> [PointerFilter.Address] in [.service(key), .registry(key)] }
        let addresses = routes + [.service(kIOHIDServiceFilterDebugKey), .registry(kIOHIDEventServicePropertiesKey)]
        self.init(serviceID: serviceID, subject: subject, observations: Dictionary(uniqueKeysWithValues: addresses.map { ($0, reading($0)) }), record: record())
        let extra = destination.map { [PointerFilter.Address.service($0), .registry($0)] } ?? []
        let missing = extra.filter { observations[$0] == nil }
        observations.merge(missing.map { ($0, reading($0)) }) { known, _ in known }
    }
}

extension PointerFilter.Observation {
    func filter(fallback: @autoclosure () -> Self?) -> (diagnostic: Self, plugin: [String: PointerFilter.Value]?) {
        let direct = self[case: \.value]?.plugin
        let record = direct == nil ? fallback() : nil
        return (record ?? self, direct ?? record?.value?.plugin)
    }

    func resolving(_ key: String, plugin: @autoclosure () -> [String: PointerFilter.Value]?, registry: (String) -> Self) -> Self {
        let direct = or(registry(key))
        return direct.or(plugin()?.property(key) ?? .unavailable(nil)).or(registry(kIOHIDEventServicePropertiesKey).nested(key))
    }

    fileprivate func or(_ fallback: @autoclosure () -> Self) -> Self {
        switch self {
        case .unavailable(nil): fallback()
        case .absent:
            switch fallback() {
            case .unavailable(nil): self
            case let reading: reading
            }
        default: self
        }
    }

    private func nested(_ key: String) -> Self {
        switch self {
        case .value(.dictionary(let fields)): fields[key].map(Self.value) ?? .unavailable(nil)
        case .value: .malformed
        case .absent: .unavailable(nil)
        default: self
        }
    }

    fileprivate var published: PointerFilter.Value? {
        get throws(PointerError) {
            switch self {
            case .value(let value): value
            case .absent, .unavailable(nil): nil
            case .unavailable(let error?): throw error
            case .malformed: throw .unsupportedDomain
            }
        }
    }

    fileprivate func quantity<Number>(_ path: KeyPath<PointerFilter.Value, Number?>) throws(PointerError) -> Number? {
        try published.map { value throws(PointerError) in try PointerError.require(value[keyPath: path], or: .unsupportedDomain) }
    }

    fileprivate var table: AccelerationTable? {
        get throws(PointerError) {
            switch self {
            case .value(.data(let bytes)): try AccelerationTable(parsing: bytes.bytes)
            case .absent, .unavailable(nil): nil
            case .unavailable(let failure?): throw failure
            default: throw .malformedTable(offset: 0, .signature)
            }
        }
    }

    var rows: [(index: Double, parameters: ParametricCurve)]? {
        get throws(PointerError) {
            switch self {
            case .absent, .unavailable(nil): nil
            case .unavailable(let failure?): throw failure
            case .value(.array(let values)) where !values.isEmpty:
                try values.indexed().map { position, value throws(PointerError) in
                    let fields = try PointerError.require(value.dictionary, or: .malformedCurve(row: position, nil))
                    let index = try PointerError.require((fields[kHIDAccelIndexKey] ?? .integer(0)).fixed, or: .malformedCurve(row: position, nil))
                    let prior = position > 0 ? values[position - 1].dictionary?[kHIDAccelIndexKey]?.fixed ?? 0 : -Double.infinity
                    try PointerError.require(index > prior, .malformedCurve(row: position, nil))
                    let terms = try ParametricCurve.Term.allCases.map { term throws(PointerError) in
                        try PointerError.require((fields[term.key] ?? .integer(0)).fixed, or: .malformedCurve(row: position, term))
                    }
                    return (index, try ParametricCurve(coefficients: terms, row: position))
                }
            default: throw .malformedCurve(row: nil, nil)
            }
        }
    }
}

extension ParametricCurve {
    init(coefficients: [Double], row: Int? = nil) throws(PointerError) { try self.init(SIMD8(chain(coefficients, repeatElement(0, count: SIMD8<Double>.scalarCount - coefficients.count))), row: row) }
}

extension ParametricCurve.Term {
    var key: String {
        switch self {
        case .linear: kHIDAccelGainLinearKey
        case .parabolic: kHIDAccelGainParabolicKey
        case .cubic: kHIDAccelGainCubicKey
        case .quartic: kHIDAccelGainQuarticKey
        case .knee: kHIDAccelTangentSpeedLinearKey
        case .rollOff: kHIDAccelTangentSpeedParabolicRootKey
        }
    }
}
