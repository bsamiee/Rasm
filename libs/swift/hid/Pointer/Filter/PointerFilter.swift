internal import Algorithms
internal import CDarwin.HID
public import CasePaths
internal import CoreFoundation
internal import Encoding
public import Foundation
internal import HIDDevices
internal import Host
internal import IOKit
internal import IOKit.hid
internal import IOKit.hidsystem
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerFilter: Equatable, Sendable {
    public struct Service: Equatable, Sendable {
        public let id: UInt64?
        public let support: [Subject: Bool]

        public static func filter(of subject: Subject, among services: some Sequence<Self>) throws(PointerError) -> PointerFilter? {
            let supported = services.filter { service in service.support[subject] == true }
            let ids = (supported.isEmpty ? services.filter { service in service.support[subject] == nil } : supported).compactMap(\.id)
            try PointerError.require(ids.count < 2, .service(ids.first ?? 0, matches: ids.count))
            return ids.first.map(PointerFilter.init(serviceID:))
        }
    }

    struct Keys: Sendable {
        static let tracking = Self(
            type: kIOHIDPointerAccelerationTypeKey, support: kIOHIDPointerAccelerationSupportKey, algorithm: kIOHIDPointerAccelerationAlgorithmKey, reportRate: kHIDPointerReportRateKey,
            resolution: kIOHIDPointerResolutionKey, driverCurves: kHIDAccelParametricCurvesKey, userCurves: kIOHIDUserPointerAccelCurvesKey, table: kIOHIDPointerAccelerationTableKey,
            settings: [
                kIOHIDPointerAccelerationMultiplierKey, kIOHIDPointerAccelerationMinimumKey, kIOHIDUseLinearScalingMouseAccelerationKey, kHIDTrackingAccelParametricCurvesKey,
                kIOHIDPointerButtonModeKey
            ])
        static let scrolling = Self(
            type: kIOHIDScrollAccelerationTypeKey, support: kIOHIDScrollAccelerationSupportKey, algorithm: kIOHIDScrollAccelerationAlgorithmKey, reportRate: kIOHIDScrollReportRateKey,
            resolution: kIOHIDScrollResolutionKey, driverCurves: kHIDScrollAccelParametricCurvesKey, userCurves: kIOHIDUserScrollAccelCurvesKey, table: kIOHIDScrollAccelerationTableKey,
            settings: WheelEvent.Axis.allCases.flatMap { axis in [axis.keys.resolution, axis.keys.table] })

        let type: String
        let support: String
        let algorithm: String
        let reportRate: String
        let resolution: String
        let driverCurves: String
        let userCurves: String
        let table: String
        fileprivate let settings: [String]

        fileprivate var all: [String] { [type, support, algorithm, reportRate, resolution, driverCurves, userCurves, table] + settings }
    }

    public enum Destination: String, CaseIterable, Codable, Sendable {
        case mouse
        case trackpad
        case shared
    }

    public enum Subject: String, CaseIterable, Codable, Sendable {
        case tracking
        case scrolling

        private func record(for destination: Destination) -> (key: String, indices: [Double]) {
            switch (self, destination) {
            case (.tracking, .mouse): (kIOHIDMouseAccelerationTypeKey, [0, 0.125, 0.5, 0.6875, 0.875, 1, 1.5, 2, 2.5, 3])
            case (.tracking, .trackpad): (kIOHIDTrackpadAccelerationType, [0, 0.125, 0.5, 0.6875, 0.875, 1, 1.5, 2, 2.5, 3])
            case (.tracking, .shared): (kIOHIDPointerAccelerationKey, [])
            case (.scrolling, .mouse): (kIOHIDMouseScrollAccelerationKey, [0, 0.125, 0x0.370Ap0, 0.3125, 0.5, 0.75, 1, 0x1.B333p0])
            case (.scrolling, .trackpad): (kIOHIDTrackpadScrollAccelerationKey, [0, 0x0.12D0p0, 0x0.2062p0, 0x0.2F0Dp0, 0.3125, 0x0.70F2p0, 0x0.9694p0, 1])
            case (.scrolling, .shared): (kIOHIDScrollAccelerationKey, [])
            }
        }

        public func systemIndices(for destination: Destination) -> [Double] { record(for: destination).indices }

        var keys: Keys { self == .tracking ? .tracking : .scrolling }

        subscript(destination: Destination) -> String { record(for: destination).key }

        var properties: [String] { keys.all + Destination.allCases.map { self[$0] } }
    }

    public enum Address: Codable, Hashable, Sendable {
        case service(String)
        case registry(String)

        public var key: String {
            switch self {
            case .service(let key), .registry(let key): key
            }
        }
    }

    @CasePathable @dynamicMemberLookup public enum Value: Codable, Equatable, Sendable {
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

        var isOn: Bool? {
            switch self {
            case .boolean(let isOn): isOn
            case .integer(let word): word != 0
            case .unsigned(let word): word != 0
            case .real, .string, .data, .array, .dictionary: nil
            }
        }

        var word: Int64? {
            switch self {
            case .integer(let word): word
            case .unsigned(let word): Int64(exactly: word)
            case .boolean, .real, .string, .data, .array, .dictionary: nil
            }
        }

        var fixed: Double? { word.map { Double($0) / Double.fixedPointScale } }

        fileprivate static func decoded(_ property: Any) -> Self? {
            switch property {
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return .boolean(number.boolValue)
            case let number as NSNumber where CFNumberIsFloatType(number): return .real(number.doubleValue)
            case let number as NSNumber: return Int64(exactly: number).map(Self.integer) ?? UInt64(exactly: number).map(Self.unsigned)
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

    @CasePathable @dynamicMemberLookup public enum Observation: Codable, Equatable, Sendable {
        case value(Value)
        case absent
        case malformed
        case unavailable(PointerError?)

        fileprivate init(_ property: Any) { self = Value.decoded(property).map(Self.value) ?? .malformed }
    }

    public enum Curves: Equatable, Sendable {
        @MemberwiseInit(.public) public struct Stop: Equatable, Sendable {
            public let index: Double
            public let parameters: ParametricCurve
        }

        case uniform(ParametricCurve)
        case interpolated([Stop])

        public static let empty = Self.interpolated([])

        func rows(for subject: Subject, destination: Destination) -> [(index: Double, parameters: ParametricCurve)] {
            switch self {
            case .uniform(let parameters):
                let indices = destination == .shared ? Destination.allCases.flatMap(subject.systemIndices) : subject.systemIndices(for: destination)
                return [indices.min(), indices.max()].compactMap(\.self).map { index in (index, parameters) }
            case .interpolated(let stops): return stops.map { stop in (stop.index, stop.parameters) }
            }
        }
    }

    public enum ButtonMode: String, CaseIterable, Codable, Sendable {
        case bothLeft
        case swapped
        case standard

        var word: Int64 {
            switch self {
            case .bothLeft: Int64(kIOHIDButtonMode_BothLeftClicks.rawValue)
            case .swapped: Int64(kIOHIDButtonMode_ReverseLeftRightClicks.rawValue)
            case .standard: Int64(kIOHIDButtonMode_EnableRightClick.rawValue)
            }
        }

        init?(word: Int64) {
            switch Self.allCases.first(where: { mode in mode.word == word }) {
            case let mode?: self = mode
            case nil: return nil
            }
        }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Change: Equatable, Sendable {
        public var destination: Destination?
        public var index: Double?
        public var curves: Curves?
        public var usesLinearScaling: Bool?
        public var resolution: Double?
        public var multiplier: Double?
        public var buttonMode: ButtonMode?
        public var minimum: Double?
        public var reportRate: Double?
        public var algorithm: Snapshot.Selection?
        public var table: AccelerationTable?
        public var scrollTables: [WheelEvent.Axis: AccelerationTable] = [:]
        public var scrollResolutions: [WheelEvent.Axis: Double] = [:]
    }

    final class Session {
        let id: UInt64
        private let client: IOHIDEventSystemClient
        private let service: IOHIDServiceClient
        private let entry: RegistryEntry?
        private var table: Result<[String: Any]?, PointerError>?
        private var debug: (diagnostic: Observation, plugin: Plugin?)?

        init(_ id: UInt64) throws(PointerError) {
            let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
            self.id = id
            self.client = client
            service = try PointerFilter.unique(id, in: PointerFilter.candidates(client))
            entry = RegistryEntry(matching: id)
        }

        private var properties: [String: Any]? {
            get throws(PointerError) {
                try entry.map { entry throws(PointerError) in
                    try PointerError.require(entry.isAttached, .service(id, matches: 0))
                    return try PointerError.require(entry.properties(or: PointerError.registry) as? [String: Any], or: .registry(KERN_FAILURE))
                }
            }
        }

        private func registry(_ key: String) -> Observation {
            let result = table ?? Result { () throws(PointerError) in try properties }
            table = result
            return switch result {
            case .success(let properties): property(key, in: properties)
            case .failure(let error): .unavailable(error)
            }
        }

        private var plugin: Plugin? {
            let filter = debug ?? PointerFilter.observation(of: kIOHIDServiceFilterDebugKey, on: service).filter(fallback: serviceRecord)
            debug = filter
            return filter.plugin
        }

        var port: Port {
            Port(
                read: { [self] address in
                    switch address {
                    case .service(let key): PointerFilter.observation(of: key, on: service).resolving(key, plugin: plugin, registry: registry)
                    case .registry(let key): entry?[key].map(Observation.init) ?? registry(key)
                    }
                }, write: write, observe: { [self] _, subject throws(PointerError) in try snapshot(subject) })
        }

        func snapshot(_ subject: Subject) throws(PointerError) -> Snapshot {
            defer { extendLifetime(self) }
            try PointerError.require(entry != nil || RegistryEntry.integer(IOHIDServiceClientGetRegistryID(service)) == id, .service(id, matches: 0))
            let properties = try properties
            return Snapshot(serviceID: id, subject: subject, record: serviceRecord) { address in
                switch address {
                case .service(let key): PointerFilter.observation(of: key, on: service)
                case .registry(let key): property(key, in: properties)
                }
            }
        }

        private func property(_ key: String, in properties: [String: Any]?) -> Observation { properties.map { $0[key].map(Observation.init) ?? .absent } ?? .unavailable(.service(id, matches: 0)) }

        private var serviceRecord: Observation? {
            let records = IOHIDEventSystemClientCopyProperty(client, kIOHIDServiceRecordsKey as CFString) as? [[String: Any]]
            let record = records?.first { record in
                let serviceID: UInt64? = RegistryEntry.integer(record[kIORegistryEntryIDKey])
                return serviceID == id
            }
            return record?[kIOHIDServiceFilterDebugKey].map { payload in
                let plugins = (payload as? [[String: Any]])?.lazy.map { filter in Observation(filter) }
                return plugins?.first { observation in observation.value.flatMap(Plugin.init) != nil } ?? Observation(payload)
            }
        }

        private func write(_ address: Address, _ value: Value) -> Update.Attempt {
            defer { extendLifetime(self) }
            (table, debug) = (nil, nil)
            return switch address {
            case .service(let key): .service(IOHIDServiceClientSetProperty(service, key as CFString, value.propertyList as AnyObject))
            case .registry(let key): entry.map { .registry($0.setProperties([key: value.propertyList] as CFDictionary)) } ?? .skipped(.service(id, matches: 0))
            }
        }
    }

    public let serviceID: UInt64

    public init(serviceID: UInt64) { self.serviceID = serviceID }

    // --- [DISCOVERY]

    public static func services() throws(PointerError) -> [Service] {
        let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        defer { extendLifetime(client) }
        return try candidates(client).map { id, service in
            let support = Subject.allCases.compactMap { subject in observation(of: subject.keys.support, on: service).value?.isOn.map { isOn in (subject, isOn) } }
            return Service(id: id, support: Dictionary(uniqueKeysWithValues: support))
        }
    }

    static func unique<Candidate>(_ id: UInt64, in services: [(id: UInt64?, service: Candidate)]) throws(PointerError) -> Candidate {
        let matches = services.filter { service in service.id == id }
        return try PointerError.require(matches.count == 1 ? matches.first?.service : nil, or: .service(id, matches: matches.count))
    }

    private static func candidates(_ client: IOHIDEventSystemClient) throws(PointerError) -> [(id: UInt64?, service: IOHIDServiceClient)] {
        let usages = [
            (kHIDPage_GenericDesktop, kHIDUsage_GD_Mouse), (kHIDPage_GenericDesktop, kHIDUsage_GD_Pointer), (kHIDPage_Digitizer, kHIDUsage_Dig_TouchPad),
            (kHIDPage_VendorDefinedStart, kHIDUsage_GD_Pointer)
        ]
        let services = client.services { service in usages.contains { page, usage in IOHIDServiceClientConformsTo(service, UInt32(page), UInt32(usage)) != 0 } }
        return try PointerError.require(services, or: .services)
    }

    private static func observation(of key: String, on service: IOHIDServiceClient) -> Observation {
        IOHIDServiceClientCopyProperty(service, key as CFString).map(Observation.init) ?? .unavailable(nil)
    }

    // --- [CHANGES]

    public func read(_ subject: Subject) throws(PointerError) -> Snapshot { try Session(serviceID).snapshot(subject) }

    public func apply(_ change: Change, replacing snapshot: Snapshot) throws(PointerError) -> Update { try apply(change, replacing: snapshot, through: Session(serviceID).port) }

    public func restore(_ update: Update) throws(PointerError) -> Update { try restore(update, through: Session(serviceID).port) }

    public func probe(_ subject: Subject, along axis: WheelEvent.Axis, index: Double? = nil, curve: ParametricCurve? = nil) throws(PointerError) -> Probe {
        try PointerError.require(index != nil || curve != nil, .unsupportedDomain)
        return try probe(subject, along: axis, index: index, curve: curve, through: Session(serviceID).port)
    }
}
