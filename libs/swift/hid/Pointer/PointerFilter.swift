internal import Algorithms
internal import CDarwin.HID
public import CasePaths
internal import CoreFoundation
internal import Encoding
public import Foundation
internal import HIDDevices
internal import IOKit
internal import IOKit.hid
internal import IOKit.hidsystem
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerFilter: Equatable, Sendable {
    public struct Service: Equatable, Sendable {
        public let id: UInt64?
        public let support: [Subject: Bool]
    }

    public enum Destination: CaseIterable, Sendable {
        case mouse
        case trackpad
        case shared
    }

    public enum Subject: CaseIterable, Sendable {
        case tracking
        case scrolling

        fileprivate var keys: (type: String, support: String, algorithm: String, reportRate: String, resolution: String, driverCurves: String, userCurves: String, table: String) {
            switch self {
            case .tracking:
                (
                    kIOHIDPointerAccelerationTypeKey, kIOHIDPointerAccelerationSupportKey, kIOHIDPointerAccelerationAlgorithmKey, kHIDPointerReportRateKey, kIOHIDPointerResolutionKey,
                    kHIDAccelParametricCurvesKey, kIOHIDUserPointerAccelCurvesKey, kIOHIDPointerAccelerationTableKey
                )
            case .scrolling:
                (
                    kIOHIDScrollAccelerationTypeKey, kIOHIDScrollAccelerationSupportKey, kIOHIDScrollAccelerationAlgorithmKey, kIOHIDScrollReportRateKey, kIOHIDScrollResolutionKey,
                    kHIDScrollAccelParametricCurvesKey, kIOHIDUserScrollAccelCurvesKey, kIOHIDScrollAccelerationTableKey
                )
            }
        }

        fileprivate subscript(destination: Destination) -> String {
            switch destination {
            case .mouse: self == .tracking ? kIOHIDMouseAccelerationTypeKey : kIOHIDMouseScrollAccelerationKey
            case .trackpad: self == .tracking ? kIOHIDTrackpadAccelerationType : kIOHIDTrackpadScrollAccelerationKey
            case .shared: self == .tracking ? kIOHIDPointerAccelerationKey : kIOHIDScrollAccelerationKey
            }
        }

        fileprivate var addresses: [Address] {
            let keys = keys
            let shared = [keys.type, keys.support, keys.algorithm, keys.reportRate, keys.resolution, keys.driverCurves, keys.userCurves, keys.table, kIOHIDServiceFilterDebugKey]
            let settings =
                self == .tracking
                ? [kIOHIDPointerAccelerationMultiplierKey, kIOHIDPointerAccelerationMinimumKey, kIOHIDUseLinearScalingMouseAccelerationKey]
                : Snapshot.Axis.allCases.flatMap { axis in [axis.keys.resolution, axis.keys.table] }
            return (shared + Destination.allCases.map { self[$0] } + settings).map(Address.service) + [.registry(keys.userCurves)]
        }
    }

    public enum Address: Hashable, Sendable {
        case service(String)
        case registry(String)
    }

    @CasePathable @dynamicMemberLookup public enum Value: Equatable, Sendable {
        case boolean(Bool)
        case integer(Int64)
        case unsigned(UInt64)
        case real(Double)
        case string(String)
        case data(Data)
        case array([Self])
        case dictionary([String: Self])

        fileprivate var propertyList: Any {
            switch self {
            case .boolean(let flag): flag
            case .integer(let word): word
            case .unsigned(let word): word
            case .real(let number): number
            case .string(let text): text
            case .data(let bytes): bytes
            case .array(let values): values.map(\.propertyList)
            case .dictionary(let fields): fields.mapValues(\.propertyList)
            }
        }

        fileprivate var flag: Bool? { self[case: \.boolean] ?? self[case: \.integer].map { $0 != 0 } }
        fileprivate var fixed: Double? { self[case: \.integer].map { Double($0) / Double.fixedPointScale } }

        fileprivate static func decoded(_ property: Any) -> Self? {
            switch property {
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return .boolean(number.boolValue)
            case let number as NSNumber where CFNumberIsFloatType(number): return .real(number.doubleValue)
            case let number as NSNumber: return RegistryEntry.integer(number).map(Self.integer) ?? RegistryEntry.integer(number).map(Self.unsigned)
            case let text as String: return .string(text)
            case let bytes as Data: return .data(bytes)
            case let items as [Any]:
                let values = items.compactMap(decoded)
                return values.count == items.count ? .array(values) : nil
            case let fields as [String: Any]:
                let values = fields.compactMapValues(decoded)
                return values.count == fields.count ? .dictionary(values) : nil
            default: return nil
            }
        }
    }

    @CasePathable @dynamicMemberLookup public enum Observation: Equatable, Sendable {
        case value(Value)
        case absent
        case malformed
        case unavailable(PointerError?)

        fileprivate init(_ property: Any) { self = Value.decoded(property).map(Self.value) ?? .malformed }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Sendable {
        public var destination: Destination?
        public var index: Double?
        public var curves: [(index: Double, parameters: ParametricCurve)]?
    }

    public struct Snapshot: Equatable, Sendable {
        public enum Axis: CaseIterable, Sendable {
            case horizontal
            case vertical
            case depth

            fileprivate var keys: (resolution: String, table: String, coordinate: String) {
                switch self {
                case .horizontal: (kIOHIDScrollResolutionXKey, kIOHIDScrollAccelerationTableXKey, "X")
                case .vertical: (kIOHIDScrollResolutionYKey, kIOHIDScrollAccelerationTableYKey, "Y")
                case .depth: (kIOHIDScrollResolutionZKey, kIOHIDScrollAccelerationTableZKey, "Z")
                }
            }
        }

        public struct Diagnostic: Equatable, Sendable {
            public let submitted: [String: Value]?
            public let selectedIndex: Double?
            public let accelerator: String?
            public let resolution: Double?
            public let rate: Double?
            public let multiplier: Double?
            public let algorithm: String?
            public let index: Double?
            public let terms: [ParametricCurve.Term: Double]
        }

        public let serviceID: UInt64
        public let subject: Subject
        let observations: [Address: Observation]

        public var userCurves: Observation { self[.service(subject.keys.userCurves)] }
        public var registryCurves: Observation { self[.registry(subject.keys.userCurves)] }
        public var diagnostic: Observation { self[.service(kIOHIDServiceFilterDebugKey)] }
        public var destination: String? { service(subject.keys.type)?.string }
        public var index: Double? { destination.flatMap(service)?.fixed ?? service(subject[.mouse])?.fixed ?? service(subject[.shared])?.fixed }

        public subscript(address: Address) -> Observation { observations[address] ?? .unavailable(nil) }

        public func diagnostic(along axis: Axis) -> Diagnostic? {
            diagnostic.value?.dictionary.flatMap { fields in
                let pointer = subject == .tracking
                let accelerator = fields[pointer ? "Pointer Accelerator" : "Scroll Accelerator ( axis: \(axis.keys.coordinate))"]?.dictionary
                let algorithm = accelerator?["Accelerator"]?.dictionary
                let terms = ParametricCurve.Term.allCases.compactMap { term in algorithm?[String(term.key.dropFirst("HIDAccel".count))]?.fixed.map { (term, $0) } }
                return fields["Class"]?.string == "IOHIDPointerScrollFilter"
                    ? Diagnostic(
                        submitted: fields["Property"]?.dictionary, selectedIndex: fields[pointer ? "PointerAccelerationValue" : "ScrollAccelerationValue"]?.fixed,
                        accelerator: accelerator?["Class"]?.string, resolution: accelerator?["Resolution"]?.fixed, rate: accelerator?["Rate"]?.fixed, multiplier: accelerator?["Multiplier"]?.fixed,
                        algorithm: algorithm?["Class"]?.string, index: algorithm?["AccelIndex"]?.fixed, terms: Dictionary(uniqueKeysWithValues: terms)) : nil
            }
        }

        public func pointerTransfer(scale: AccelerationCurve.Scale = .init()) throws(PointerError) -> PointerTransfer? {
            let keys = subject.keys
            let resolution = subject == .tracking ? service(keys.resolution)?.fixed : nil
            let isLinear = destination == subject[.mouse] && service(kIOHIDUseLinearScalingMouseAccelerationKey)?.flag == true
            let rate = service(keys.reportRate)?.integer.flatMap { rate in rate > 0 && !isLinear ? Double(rate) : nil }
            let multiplier = service(kIOHIDPointerAccelerationMultiplierKey)?.fixed.flatMap { multiplier in multiplier != 0 && !isLinear ? multiplier : nil }
            let gain = isLinear ? index.flatMap { index in index == 0 ? service(kIOHIDPointerAccelerationMinimumKey)?.fixed : index }.flatMap { $0 > 0 ? $0 : nil } : nil
            return try resolution.flatMap { resolution throws(PointerError) in
                let scaling = try gain.map { gain throws(PointerError) in AccelerationCurve.parametric(try ParametricCurve(linear: gain * resolution / scale.pointsPerInch)) }
                let curve = try isLinear ? scaling : curve(tables: [keys.table])
                return try curve.map { curve throws(PointerError) in try PointerTransfer(curve, resolution: resolution, reportRate: rate, fixedMultiplier: multiplier ?? 1, scale: scale) }
            }
        }

        public func wheelTransfer(along axis: Axis, scale: AccelerationCurve.Scale = .init(), linesPerUnit: Double? = nil) throws(PointerError) -> WheelTransfer? {
            let keys = subject.keys
            let resolution = subject == .scrolling ? service(axis.keys.resolution)?.fixed ?? service(keys.resolution)?.fixed : nil
            let rate = service(keys.reportRate)?.fixed.flatMap { rate in rate > 0 ? rate : nil } ?? scale.frameRate
            return try resolution.flatMap { resolution throws(PointerError) in
                try curve(tables: [axis.keys.table, keys.table]).map { curve throws(PointerError) in
                    try WheelTransfer(curve, resolution: resolution, reportRate: rate, scale: scale, linesPerUnit: linesPerUnit)
                }
            }
        }

        private func curve(tables: [String]) throws(PointerError) -> AccelerationCurve? {
            let algorithm = service(subject.keys.algorithm)?.integer ?? Int64(kIOHIDAccelerationAlgorithmTypeDefault)
            func table(at index: Double) throws(PointerError) -> AccelerationCurve? {
                try tables.firstNonNil { key in service(key)?.data }.map { bytes throws(PointerError) in try AccelerationCurve.table(AccelerationTable(parsing: bytes.bytes), index: index) }
            }
            return switch (index, algorithm) {
            case (let index?, _) where index < 0: nil
            case (let index?, Int64(kIOHIDAccelerationAlgorithmTypeParametric)): try parameters(at: index)
            case (let index?, Int64(kIOHIDAccelerationAlgorithmTypeTable)): try table(at: index)
            case (let index?, Int64(kIOHIDAccelerationAlgorithmTypeDefault)):
                switch try? parameters(at: index) {
                case let curve?: curve
                case nil: try table(at: index)
                }
            default: nil
            }
        }

        private func parameters(at index: Double) throws(PointerError) -> AccelerationCurve? {
            let user = [userCurves, registryCurves].first { reading in reading.is(\.malformed) || reading.is(\.value) }
            let rows: [Value]? =
                switch user {
                case .value(.array(let rows))? where !rows.isEmpty: rows
                case .value(.array)?, nil: service(subject.keys.driverCurves)?.array
                default: throw .malformedCurve(row: nil, nil)
                }
            return try rows.map { rows throws(PointerError) in
                let series = try rows.indexed().map { position, row throws(PointerError) in try ParametricCurve.row(row, at: position) }
                return AccelerationCurve.parametric(try ParametricCurve(interpolating: series, at: index))
            }
        }

        private func service(_ key: String) -> Value? { self[.service(key)].value }

        fileprivate func writes(for change: Change) throws(PointerError) -> (writes: [(address: Address, value: Value)], context: [Address]) {
            let keys = subject.keys
            let requested = change.destination.map { subject[$0] }
            let selected = requested ?? destination.flatMap { name in Destination.allCases.contains { subject[$0] == name } ? name : nil }
            let rows = try change.curves.map { curves throws(PointerError) -> (address: Address, value: Value) in
                let words = try curves.map { curve throws(PointerError) in try PointerError.require(curve.index.fixedPointWord, or: .unrepresentable(curve.index)) }
                let misplaced = words.indices.dropFirst().first { row in words[row] <= words[row - 1] }
                try PointerError.require(misplaced == nil, .malformedCurve(row: misplaced, nil))
                return (.registry(keys.userCurves), .array(try zip(words, curves).map { word, curve throws(PointerError) in try curve.parameters.row(at: word) }))
            }
            let index = try change.index.map { index throws(PointerError) -> (address: Address, value: Value) in
                let name = try PointerError.require(selected, or: .unresolvedDestination(subject))
                return (.service(name), .integer(Int64(try PointerError.require(index.fixedPointWord, or: .unrepresentable(index)))))
            }
            let type = requested.map { name in (address: Address.service(keys.type), value: Value.string(name)) }
            let writes = [rows, index, type].compactMap(\.self)
            return (writes, Array((writes.map { write in write.address } + [keys.type, selected].compactMap(\.self).map(Address.service)).uniqued()))
        }
    }

    public struct Update: Equatable, Sendable {
        @CasePathable @dynamicMemberLookup public enum Attempt: Equatable, Sendable {
            case unchanged
            case skipped(PointerError)
            case service(Bool)
            case registry(Int32)

            public var isAccepted: Bool { self == .service(true) || self == .registry(KERN_SUCCESS) }

            fileprivate func failure(at address: Address) -> PointerError? {
                switch self {
                case .skipped(let failure): failure
                case .service, .registry: isAccepted ? nil : .refused(address)
                case .unchanged: nil
                }
            }
        }

        public struct Field: Equatable, Sendable {
            public let address: Address
            public let original: Observation
            public let encoded: Value?
            public let attempt: Attempt
            public let observed: Observation
        }

        public let serviceID: UInt64
        public let subject: Subject
        public let fields: [Field]
        fileprivate let selector: Observation
    }

    struct Port {
        var isCancelled: () -> Bool = { Task.isCancelled }
        let read: (Address) -> Observation
        let write: (Address, Value) -> Update.Attempt
        let observe: (Address) -> Observation
    }

    public let serviceID: UInt64

    public init(serviceID: UInt64) { self.serviceID = serviceID }

    // --- [DISCOVERY]

    public static func services() throws(PointerError) -> [Service] {
        try withCandidates { candidates in
            candidates.map { id, service in
                let support = Subject.allCases.compactMap { subject in observation(of: subject.keys.support, on: service).value?.flag.map { flag in (subject, flag) } }
                return Service(id: id, support: Dictionary(uniqueKeysWithValues: support))
            }
        }
    }

    static func unique<Candidate>(_ id: UInt64, in services: [(id: UInt64?, service: Candidate)]) throws(PointerError) -> Candidate {
        let matches = services.filter { service in service.id == id }
        return try PointerError.require(matches.count == 1 ? matches.first?.service : nil, or: .service(id, matches: matches.count))
    }

    private static func withCandidates<Result>(_ body: ([(id: UInt64?, service: IOHIDServiceClient)]) throws(PointerError) -> Result) throws(PointerError) -> Result {
        let usages = [
            (kHIDPage_GenericDesktop, kHIDUsage_GD_Mouse), (kHIDPage_GenericDesktop, kHIDUsage_GD_Pointer), (kHIDPage_Digitizer, kHIDUsage_Dig_TouchPad),
            (kHIDPage_VendorDefinedStart, kHIDUsage_GD_Pointer)
        ]
        return try withExtendedLifetime(IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)) { client throws(PointerError) in
            let services = client.services { service in usages.contains { page, usage in IOHIDServiceClientConformsTo(service, UInt32(page), UInt32(usage)) != 0 } }
            return try body(PointerError.require(services, or: .services))
        }
    }

    private func withService<Result>(_ body: (IOHIDServiceClient) throws(PointerError) -> Result) throws(PointerError) -> Result {
        try Self.withCandidates { candidates throws(PointerError) in try body(Self.unique(serviceID, in: candidates)) }
    }

    private func withRegistryEntry<Result>(_ body: (RegistryEntry) -> Result) -> Result? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(serviceID))
        return (entry == IO_OBJECT_NULL ? nil : RegistryEntry(entry)).flatMap { entry in
            defer { _ = IOObjectRelease(entry.object) }
            return entry.id == serviceID ? body(entry) : nil
        }
    }

    // --- [READING]

    public func read(_ subject: Subject) throws(PointerError) -> Snapshot {
        try withService { service throws(PointerError) in
            let key = subject.keys.type
            let selected = Self.observation(of: key, on: service)
            let addresses = Set(subject.addresses + [selected.value?.string].compactMap(\.self).map(Address.service))
            let readings = addresses.map { address in (address, address == .service(key) ? selected : observation(at: address, on: service)) }
            return Snapshot(serviceID: serviceID, subject: subject, observations: Dictionary(uniqueKeysWithValues: readings))
        }
    }

    private func observation(at address: Address, on service: IOHIDServiceClient) -> Observation {
        switch address {
        case .service(let key): Self.observation(of: key, on: service)
        case .registry(let key): withRegistryEntry { entry in Self.observation(of: key, in: entry) } ?? .unavailable(.service(serviceID, matches: 0))
        }
    }

    private static func observation(of key: String, on service: IOHIDServiceClient) -> Observation {
        IOHIDServiceClientCopyProperty(service, key as CFString).map(Observation.init) ?? .unavailable(nil)
    }

    private static func observation(of key: String, in entry: RegistryEntry) -> Observation { entry.property(key).map(Observation.init) ?? properties(of: entry, for: key) }

    private static func properties(of entry: RegistryEntry, for key: String) -> Observation {
        var copied: Unmanaged<CFMutableDictionary>?
        let status = unsafe IORegistryEntryCreateCFProperties(entry.object, &copied, kCFAllocatorDefault, 0)
        let properties = unsafe copied?.takeRetainedValue() as? [String: Any]
        return status == KERN_SUCCESS ? properties.map { properties in properties[key].map(Observation.init) ?? .absent } ?? .malformed : .unavailable(.registry(status))
    }

    // --- [APPLICATION]

    public func apply(_ change: Change, replacing snapshot: Snapshot) throws(PointerError) -> Update {
        try withService { service throws(PointerError) in try apply(change, replacing: snapshot, through: port(to: service, for: snapshot.subject)) }
    }

    func apply(_ change: Change, replacing snapshot: Snapshot, through port: Port) throws(PointerError) -> Update {
        try PointerError.require(snapshot.serviceID == serviceID, .staleSnapshot)
        let (writes, context) = try snapshot.writes(for: change)
        var installed: [Address: Observation] = [:]
        var failure: PointerError?
        let fields = writes.map { address, value in
            let original = snapshot[address]
            let obstacle = failure ?? (port.isCancelled() ? .cancelled : context.first { key in port.read(key) != (installed[key] ?? snapshot[key]) }.map(PointerError.conflict))
            let attempt = obstacle.map(Update.Attempt.skipped) ?? (original == .value(value) ? .unchanged : port.write(address, value))
            installed[address] = attempt.isAccepted ? .value(value) : nil
            failure = attempt.failure(at: address)
            return (address: address, original: original, encoded: Optional(value), attempt: attempt)
        }
        try fields.first { field in field.attempt != .unchanged }?.attempt.skipped?.raise()
        let selector = Address.service(snapshot.subject.keys.type)
        return update(snapshot.subject, selector: installed[selector] ?? snapshot[selector], fields, observe: port.observe)
    }

    private func port(to service: IOHIDServiceClient, for subject: Subject) -> Port {
        var readback: Result<Snapshot, PointerError>?
        return Port(
            read: { address in observation(at: address, on: service) },
            write: { address, value in
                switch address {
                case .service(let key): .service(IOHIDServiceClientSetProperty(service, key as CFString, value.propertyList as AnyObject))
                case .registry(let key):
                    withRegistryEntry { entry in .registry(IORegistryEntrySetCFProperties(entry.object, [key: value.propertyList] as CFDictionary)) } ?? .skipped(.service(serviceID, matches: 0))
                }
            },
            observe: { address in
                let result = readback ?? Result { () throws(PointerError) in try read(subject) }
                readback = result
                return result.success?[address] ?? .unavailable(result.failure)
            })
    }

    private func update(
        _ subject: Subject, selector: Observation, _ fields: [(address: Address, original: Observation, encoded: Value?, attempt: Update.Attempt)], observe: (Address) -> Observation
    ) -> Update {
        Update(
            serviceID: serviceID, subject: subject,
            fields: fields.map { address, original, encoded, attempt in Update.Field(address: address, original: original, encoded: encoded, attempt: attempt, observed: observe(address)) },
            selector: selector)
    }

    // --- [RESTORATION]

    public func restore(_ update: Update) throws(PointerError) -> Update { try withService { service throws(PointerError) in try restore(update, through: port(to: service, for: update.subject)) } }

    func restore(_ update: Update, through port: Port) throws(PointerError) -> Update {
        try PointerError.require(update.serviceID == serviceID, .staleSnapshot)
        try PointerError.require(!port.isCancelled(), .cancelled)
        let selector = Address.service(update.subject.keys.type)
        var expected = update.selector
        var failure: PointerError?
        let fields = update.fields.reversed().map { field in
            let isInstalled = field.observed.value == field.encoded
            let attempt: Update.Attempt =
                switch (field.attempt.isAccepted, failure, field.observed, field.original) {
                case (false, _, _, _): .unchanged
                case (true, let error?, _, _): .skipped(error)
                case (true, _, _, _) where port.isCancelled(): .skipped(.cancelled)
                case (true, _, .unavailable, _): .skipped(.unconfirmed(field.address))
                case (true, _, _, _) where field.address != selector && port.read(selector) != expected: .skipped(.conflict(selector))
                case (true, _, let observed, .value(let original)) where isInstalled: port.read(field.address) == observed ? port.write(field.address, original) : .skipped(.conflict(field.address))
                case (true, _, _, _): .skipped(isInstalled ? .unrestorable(field.address) : .conflict(field.address))
                }
            failure = failure ?? attempt.failure(at: field.address)
            expected = attempt.isAccepted && field.address == selector ? field.original : expected
            return (address: field.address, original: field.observed, encoded: field.original.value, attempt: attempt)
        }
        return self.update(update.subject, selector: expected, fields, observe: port.observe)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ParametricCurve {
    fileprivate static func row(_ value: PointerFilter.Value, at position: Int) throws(PointerError) -> (index: Double, parameters: Self) {
        let fields = try PointerError.require(value.dictionary, or: .malformedCurve(row: position, nil))
        let number = { (key: String, term: Term?) throws(PointerError) -> Double in
            switch fields[key] {
            case nil: 0
            case let word?: try PointerError.require(word.fixed, or: .malformedCurve(row: position, term))
            }
        }
        let terms = try Term.allCases.map { term throws(PointerError) in try number(term.key, term) }
        return (try number(kHIDAccelIndexKey, nil), try Self(SIMD8<Double>(chain(terms, repeatElement(0, count: SIMD8<Double>.scalarCount - terms.count))), row: position))
    }

    fileprivate func row(at index: Int32) throws(PointerError) -> PointerFilter.Value {
        let words = try encodedWords()
        let terms = Term.allCases.map { term in (term.key, PointerFilter.Value.integer(Int64(words[term.rawValue]))) }
        return .dictionary(Dictionary(uniqueKeysWithValues: terms + [(kHIDAccelIndexKey, .integer(Int64(index)))]))
    }
}

extension ParametricCurve.Term {
    fileprivate var key: String {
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
