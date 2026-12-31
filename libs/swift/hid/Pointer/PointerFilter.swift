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

        fileprivate var keys:
            (
                type: String, support: String, algorithm: String, reportRate: String, resolution: String, driverCurves: String, userCurves: String, table: String,
                destinations: [Destination: String], settings: [String]
            )
        {
            switch self {
            case .tracking:
                (
                    kIOHIDPointerAccelerationTypeKey, kIOHIDPointerAccelerationSupportKey, kIOHIDPointerAccelerationAlgorithmKey, kHIDPointerReportRateKey, kIOHIDPointerResolutionKey,
                    kHIDAccelParametricCurvesKey, kIOHIDUserPointerAccelCurvesKey, kIOHIDPointerAccelerationTableKey,
                    [.mouse: kIOHIDMouseAccelerationTypeKey, .trackpad: kIOHIDTrackpadAccelerationType, .shared: kIOHIDPointerAccelerationKey],
                    [kIOHIDPointerAccelerationMultiplierKey, kIOHIDPointerAccelerationMinimumKey, kIOHIDUseLinearScalingMouseAccelerationKey]
                )
            case .scrolling:
                (
                    kIOHIDScrollAccelerationTypeKey, kIOHIDScrollAccelerationSupportKey, kIOHIDScrollAccelerationAlgorithmKey, kIOHIDScrollReportRateKey, kIOHIDScrollResolutionKey,
                    kHIDScrollAccelParametricCurvesKey, kIOHIDUserScrollAccelCurvesKey, kIOHIDScrollAccelerationTableKey,
                    [.mouse: kIOHIDMouseScrollAccelerationKey, .trackpad: kIOHIDTrackpadScrollAccelerationKey, .shared: kIOHIDScrollAccelerationKey],
                    [
                        kIOHIDScrollResolutionXKey, kIOHIDScrollResolutionYKey, kIOHIDScrollResolutionZKey, kIOHIDScrollAccelerationTableXKey, kIOHIDScrollAccelerationTableYKey,
                        kIOHIDScrollAccelerationTableZKey
                    ]
                )
            }
        }

        fileprivate var addresses: [Address] {
            let keys = keys
            let shared = [keys.type, keys.support, keys.algorithm, keys.reportRate, keys.resolution, keys.driverCurves, keys.userCurves, keys.table, kIOHIDServiceFilterDebugKey]
            return (shared + keys.destinations.values + keys.settings).map(Address.service) + [.registry(keys.userCurves)]
        }
    }

    public enum Address: Hashable, Sendable {
        case service(String)
        case registry(String)
    }

    @CasePathable @dynamicMemberLookup public enum Value: Equatable, Sendable {
        case boolean(Bool)
        case integer(Int64)
        case real(Double)
        case string(String)
        case data(Data)
        case array([Self])
        case dictionary([String: Self])

        fileprivate static func decoded(_ property: Any) -> Self? {
            switch property {
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return .boolean(number.boolValue)
            case let number as NSNumber: return CFNumberIsFloatType(number) ? .real(number.doubleValue) : .integer(number.int64Value)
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

        fileprivate var propertyList: Any {
            switch self {
            case .boolean(let flag): flag
            case .integer(let word): word
            case .real(let number): number
            case .string(let text): text
            case .data(let bytes): bytes
            case .array(let values): values.map(\.propertyList)
            case .dictionary(let fields): fields.mapValues(\.propertyList)
            }
        }

        fileprivate var flag: Bool? {
            switch self {
            case .boolean(let flag): flag
            case .integer(let word): word != 0
            default: nil
            }
        }

        fileprivate var fixed: Double? {
            switch self {
            case .integer(let word): Double(word) / Double.fixedPointScale
            default: nil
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
        public enum Axis: Sendable {
            case horizontal
            case vertical
        }

        public let serviceID: UInt64
        public let subject: Subject
        let observations: [Address: Observation]

        public subscript(address: Address) -> Observation { observations[address] ?? .unavailable(nil) }

        public var userCurves: Observation { self[.service(subject.keys.userCurves)] }
        public var registryCurves: Observation { self[.registry(subject.keys.userCurves)] }
        public var diagnostic: Observation { self[.service(kIOHIDServiceFilterDebugKey)] }
        public var destination: String? { service(subject.keys.type)?.string }
        public var index: Double? { [destination, subject.keys.destinations[.mouse], subject.keys.destinations[.shared]].firstNonNil { name in name.flatMap(service)?.fixed } }

        private func service(_ key: String) -> Value? { self[.service(key)].value }

        // --- [PREDICTION]

        public func pointerTransfer() throws(PointerError) -> PointerTransfer? {
            let keys = subject.keys
            let resolution = subject == .tracking ? service(keys.resolution)?.fixed : nil
            let isLinear = destination == keys.destinations[.mouse] && service(kIOHIDUseLinearScalingMouseAccelerationKey)?.flag == true
            let rate = service(keys.reportRate)?.integer.flatMap { rate in rate > 0 && !isLinear ? Double(rate) : nil }
            let multiplier = service(kIOHIDPointerAccelerationMultiplierKey)?.fixed.flatMap { multiplier in multiplier != 0 && !isLinear ? multiplier : nil }
            let gain = isLinear ? index.flatMap { index in index == 0 ? service(kIOHIDPointerAccelerationMinimumKey)?.fixed : index } : nil
            return try resolution.flatMap { resolution throws(PointerError) in
                let scaling = try gain.map { gain throws(PointerError) in AccelerationCurve.parametric(try ParametricCurve(linear: gain * resolution / PointerTransfer.pointRate)) }
                let curve = try isLinear ? scaling : curve(tables: [keys.table])
                return try curve.map { curve throws(PointerError) in try PointerTransfer(curve, resolution: resolution, reportRate: rate, fixedMultiplier: multiplier ?? 1) }
            }
        }

        public func wheelTransfer(along axis: Axis) throws(PointerError) -> WheelTransfer? {
            let keys = subject.keys
            let (resolutionKey, tableKey) =
                switch axis {
                case .horizontal: (kIOHIDScrollResolutionXKey, kIOHIDScrollAccelerationTableXKey)
                case .vertical: (kIOHIDScrollResolutionYKey, kIOHIDScrollAccelerationTableYKey)
                }
            let resolution = subject == .scrolling ? [resolutionKey, keys.resolution].firstNonNil { key in service(key)?.fixed } : nil
            let rate = service(keys.reportRate)?.fixed.flatMap { rate in rate > 0 ? rate : nil } ?? PointerTransfer.normalizationRate
            return try resolution.flatMap { resolution throws(PointerError) in
                try curve(tables: [tableKey, keys.table]).map { curve throws(PointerError) in try WheelTransfer(curve, resolution: resolution, reportRate: rate) }
            }
        }

        private func curve(tables: [String]) throws(PointerError) -> AccelerationCurve? {
            let algorithm = service(subject.keys.algorithm)?.integer ?? Int64(kIOHIDAccelerationAlgorithmTypeDefault)
            return try index.flatMap { index in index >= 0 ? index : nil }.flatMap { index throws(PointerError) in
                switch (algorithm, Result { () throws(PointerError) in try parameters(at: index) }) {
                case (Int64(kIOHIDAccelerationAlgorithmTypeParametric), let curve): try curve.get()
                case (Int64(kIOHIDAccelerationAlgorithmTypeDefault), .success(let curve?)): curve
                case (Int64(kIOHIDAccelerationAlgorithmTypeDefault), _), (Int64(kIOHIDAccelerationAlgorithmTypeTable), _):
                    try tables.firstNonNil { key in service(key)?.data }.map { bytes throws(PointerError) in
                        try AccelerationCurve.table(AccelerationTable(parsing: bytes.bytes), index: index)
                    }
                default: nil
                }
            }
        }

        private func parameters(at index: Double) throws(PointerError) -> AccelerationCurve? {
            let rows = [userCurves.value, registryCurves.value, service(subject.keys.driverCurves)].firstNonNil { value in
                value?.array.flatMap { rows in rows.isEmpty ? nil : rows }
            }
            return try rows.map { rows throws(PointerError) in
                let series = try rows.indexed().map { position, row throws(PointerError) in try ParametricCurve.row(row, at: position) }
                return AccelerationCurve.parametric(try ParametricCurve(interpolating: series, at: index))
            }
        }

        // --- [ENCODING]

        fileprivate func writes(for change: Change) throws(PointerError) -> (writes: [(address: Address, value: Value)], context: [Address]) {
            let keys = subject.keys
            let requested = change.destination.flatMap { destination in keys.destinations[destination] }
            let selected = requested ?? keys.destinations.values.first { name in name == destination }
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
            return (writes, writes.map { write in write.address } + [keys.type, selected].compactMap(\.self).map(Address.service))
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

    private func withRegistryEntry<Result>(_ body: (io_registry_entry_t) -> Result) -> Result? {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(serviceID))
        defer { _ = IOObjectRelease(entry) }
        return entry == IO_OBJECT_NULL ? nil : body(entry)
    }

    // --- [READING]

    public func read(_ subject: Subject) throws(PointerError) -> Snapshot {
        try withService { service throws(PointerError) in
            let selected = Self.observation(of: subject.keys.type, on: service).value?.string
            let addresses = Set(subject.addresses + [selected].compactMap(\.self).map(Address.service))
            return Snapshot(
                serviceID: serviceID, subject: subject, observations: Dictionary(uniqueKeysWithValues: addresses.map { address in (address, observation(at: address, on: service)) }))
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

    private static func observation(of key: String, in entry: io_registry_entry_t) -> Observation {
        var copied: Unmanaged<CFMutableDictionary>?
        let status = unsafe IORegistryEntryCreateCFProperties(entry, &copied, kCFAllocatorDefault, 0)
        let properties = unsafe copied?.takeRetainedValue() as? [String: Any]
        return status == KERN_SUCCESS ? properties.map { properties in properties[key].map(Observation.init) ?? .absent } ?? .malformed : .unavailable(.registry(status))
    }

    // --- [APPLICATION]

    public func apply(_ change: Change, replacing snapshot: Snapshot) throws(PointerError) -> Update {
        try withService { service throws(PointerError) in try apply(change, replacing: snapshot, through: port(to: service)) }
    }

    func apply(_ change: Change, replacing snapshot: Snapshot, through port: Port) throws(PointerError) -> Update {
        try PointerError.require(snapshot.serviceID == serviceID, .staleSnapshot)
        let (writes, context) = try snapshot.writes(for: change)
        let submission = writes.reduce(into: (attempts: [Update.Attempt](), installed: [Address: Value](), failure: PointerError?.none)) { submission, write in
            let installed = submission.installed
            func conflict() -> Address? {
                context.first { address in
                    switch (installed[address], port.read(address)) {
                    case (_?, .unavailable): false
                    case (let value, let fresh): fresh != value.map(Observation.value) ?? snapshot[address]
                    }
                }
            }
            let obstacle = submission.failure ?? (port.isCancelled() ? .cancelled : conflict().map(PointerError.conflict))
            let attempt = obstacle.map(Update.Attempt.skipped) ?? (snapshot[write.address] == .value(write.value) ? .unchanged : port.write(write.address, write.value))
            submission.attempts.append(attempt)
            submission.installed[write.address] = attempt.isAccepted ? write.value : installed[write.address]
            submission.failure = attempt.failure(at: write.address)
        }
        try submission.attempts.first { attempt in attempt != .unchanged }?.skipped?.raise()
        return update(snapshot.subject, zip(writes, submission.attempts).map { write, attempt in (write.address, snapshot[write.address], write.value, attempt) }, observe: port.observe)
    }

    private func port(to service: IOHIDServiceClient) -> Port {
        Port(
            read: { address in observation(at: address, on: service) },
            write: { address, value in
                switch address {
                case .service(let key): .service(IOHIDServiceClientSetProperty(service, key as CFString, value.propertyList as AnyObject))
                case .registry(let key):
                    withRegistryEntry { entry in .registry(IORegistryEntrySetCFProperties(entry, [key: value.propertyList] as CFDictionary)) } ?? .skipped(.service(serviceID, matches: 0))
                }
            },
            observe: { address in
                do throws(PointerError) { return try withService { service in observation(at: address, on: service) } } catch { return .unavailable(error) }
            })
    }

    private func update(
        _ subject: Subject, _ fields: [(address: Address, original: Observation, encoded: Value?, attempt: Update.Attempt)], observe: (Address) -> Observation
    ) -> Update {
        Update(
            serviceID: serviceID, subject: subject,
            fields: fields.map { address, original, encoded, attempt in Update.Field(address: address, original: original, encoded: encoded, attempt: attempt, observed: observe(address)) })
    }

    // --- [RESTORATION]

    public func restore(_ update: Update) throws(PointerError) -> Update {
        try withService { service throws(PointerError) in try restore(update, through: port(to: service)) }
    }

    func restore(_ update: Update, through port: Port) throws(PointerError) -> Update {
        try PointerError.require(update.serviceID == serviceID, .staleSnapshot)
        try PointerError.require(!port.isCancelled(), .cancelled)
        let fields = update.fields.reversed().map { field in
            let isInstalled = field.observed.value == field.encoded
            let attempt: Update.Attempt =
                switch (field.attempt.isAccepted, field.observed, field.original) {
                case (false, _, _): .unchanged
                case (true, .unavailable, _): .skipped(.unconfirmed(field.address))
                case (true, let observed, .value(let original)) where isInstalled:
                    port.isCancelled() ? .skipped(.cancelled) : port.read(field.address) == observed ? port.write(field.address, original) : .skipped(.conflict(field.address))
                case (true, _, _): .skipped(isInstalled ? .unrestorable(field.address) : .conflict(field.address))
                }
            return (address: field.address, original: field.observed, encoded: field.original.value, attempt: attempt)
        }
        return self.update(update.subject, fields, observe: port.observe)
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
        return (try number(kHIDAccelIndexKey, nil), try Self(SIMD8<Double>(terms + [0, 0]), row: position))
    }

    fileprivate func row(at index: Int32) throws(PointerError) -> PointerFilter.Value {
        let words = try encoded().terms * Double.fixedPointScale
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
