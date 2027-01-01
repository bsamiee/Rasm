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

        public func systemStops(for destination: Destination) -> [Double] {
            switch (self, destination) {
            case (_, .shared): []
            case (.tracking, .mouse), (.tracking, .trackpad): [0, 0.125, 0.5, 0.6875, 0.875, 1, 1.5, 2, 2.5, 3]
            case (.scrolling, .mouse): [0, 0.125, 0x0.370Ap0, 0.3125, 0.5, 0.75, 1, 0x1.B333p0]
            case (.scrolling, .trackpad): [0, 0x0.12D0p0, 0x0.2062p0, 0x0.2F0Dp0, 0.3125, 0x0.70F2p0, 0x0.9694p0, 1]
            }
        }

        var keys: (type: String, support: String, algorithm: String, reportRate: String, resolution: String, driverCurves: String, userCurves: String, table: String) {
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

        subscript(destination: Destination) -> String {
            switch destination {
            case .mouse: self == .tracking ? kIOHIDMouseAccelerationTypeKey : kIOHIDMouseScrollAccelerationKey
            case .trackpad: self == .tracking ? kIOHIDTrackpadAccelerationType : kIOHIDTrackpadScrollAccelerationKey
            case .shared: self == .tracking ? kIOHIDPointerAccelerationKey : kIOHIDScrollAccelerationKey
            }
        }

        var properties: [String] {
            let keys = keys
            let shared = [keys.type, keys.support, keys.algorithm, keys.reportRate, keys.resolution, keys.driverCurves, keys.userCurves, keys.table]
            let settings =
                self == .tracking
                ? [kIOHIDPointerAccelerationMultiplierKey, kIOHIDPointerAccelerationMinimumKey, kIOHIDUseLinearScalingMouseAccelerationKey, kHIDTrackingAccelParametricCurvesKey]
                : Snapshot.Axis.allCases.flatMap { axis in [axis.keys.resolution, axis.keys.table] }
            return shared + Destination.allCases.map { self[$0] } + settings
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

        var flag: Bool? {
            switch self {
            case .boolean(let flag): flag
            case .integer(let word): word != 0
            case .unsigned(let word): word != 0
            default: nil
            }
        }

        var word: Int64? {
            switch self {
            case .integer(let word): word
            case .unsigned(let word): Int64(exactly: word)
            default: nil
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

    private final class Session {
        let id: UInt64
        let client: IOHIDEventSystemClient
        let service: IOHIDServiceClient
        let entry: RegistryEntry?

        init(_ id: UInt64) throws(PointerError) {
            let client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
            self.id = id
            self.client = client
            service = try PointerFilter.unique(id, in: PointerFilter.candidates(client))
            let object = IORegistryEntryIDMatching(id).map { IOServiceGetMatchingService(kIOMainPortDefault, $0) } ?? IO_OBJECT_NULL
            entry = object == IO_OBJECT_NULL ? nil : RegistryEntry(object)
            try PointerError.require(object == IO_OBJECT_NULL || entry?.id == id, .service(id, matches: 0))
        }

        deinit {
            switch entry {
            case let entry?: _ = IOObjectRelease(entry.object)
            case nil: ()
            }
        }

        private var properties: NSDictionary? {
            get throws(PointerError) {
                try entry.map { entry throws(PointerError) in
                    let attached = unsafe IORegistryEntryInPlane(entry.object, kIOServicePlane) != 0
                    try PointerError.require(attached, .service(id, matches: 0))
                    var copied: Unmanaged<CFMutableDictionary>?
                    let status = unsafe IORegistryEntryCreateCFProperties(entry.object, &copied, kCFAllocatorDefault, 0)
                    let values = unsafe copied?.takeRetainedValue()
                    try PointerError.require(status == KERN_SUCCESS, .registry(status))
                    return try PointerError.require(values, or: .registry(KERN_FAILURE)) as NSDictionary
                }
            }
        }

        var port: Port {
            var table: Result<NSDictionary?, PointerError>?
            var debug: (diagnostic: Observation, plugin: [String: Value]?)?
            func registry(_ key: String) -> Observation {
                let result = table ?? Result { () throws(PointerError) in try properties }
                table = result
                return switch result {
                case .success(let properties): property(key, in: properties)
                case .failure(let error): .unavailable(error)
                }
            }
            func plugin() -> [String: Value]? {
                let filter = debug ?? PointerFilter.observation(of: kIOHIDServiceFilterDebugKey, on: service).filter(fallback: serviceRecord)
                debug = filter
                return filter.plugin
            }
            return Port(
                read: { [self] address in
                    switch address {
                    case .service(let key): PointerFilter.observation(of: key, on: service).resolving(key, plugin: plugin(), registry: registry)
                    case .registry(let key): entry?.property(key).map(Observation.init) ?? registry(key)
                    }
                },
                write: { [self] address, value in
                    table = nil
                    debug = nil
                    return write(address, value)
                }, observe: { [self] _, subject throws(PointerError) in try snapshot(subject) })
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

        private func property(_ key: String, in properties: NSDictionary?) -> Observation { properties.map { $0[key].map(Observation.init) ?? .absent } ?? .unavailable(.service(id, matches: 0)) }

        private var serviceRecord: Observation? {
            let key = kIOHIDServiceRecordsKey as CFString
            let records = IOHIDEventSystemClientCopyProperty(client, key) as? NSArray
            let record =
                records?.first { element in
                    let serviceID: UInt64? = RegistryEntry.integer((element as? NSDictionary)?[kIORegistryEntryIDKey])
                    return serviceID == id
                } as? NSDictionary
            return switch record?[kIOHIDServiceFilterDebugKey] {
            case let filters as NSArray:
                filters.firstNonNil { element -> Observation? in
                    let wrapper = element as? NSDictionary
                    let plugin = wrapper?["plugin"] as? NSDictionary ?? wrapper
                    return plugin?["Class"] as? String == Value.filterClass ? plugin.map(Observation.init) : nil
                }
            case let payload?: Observation(payload)
            case nil: nil
            }
        }

        private func write(_ address: Address, _ value: Value) -> Update.Attempt {
            defer { extendLifetime(self) }
            return switch address {
            case .service(let key): .service(IOHIDServiceClientSetProperty(service, key as CFString, value.propertyList as AnyObject))
            case .registry(let key): entry.map { .registry(IORegistryEntrySetCFProperties($0.object, [key: value.propertyList] as CFDictionary)) } ?? .skipped(.service(id, matches: 0))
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
            let support = Subject.allCases.compactMap { subject in observation(of: subject.keys.support, on: service).value?.flag.map { flag in (subject, flag) } }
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

    // --- [OPERATIONS]

    public func read(_ subject: Subject) throws(PointerError) -> Snapshot { try Session(serviceID).snapshot(subject) }

    public func apply(_ change: Change, replacing snapshot: Snapshot) throws(PointerError) -> Update { try apply(change, replacing: snapshot, through: Session(serviceID).port) }

    public func restore(_ update: Update) throws(PointerError) -> Update { try restore(update, through: Session(serviceID).port) }
}
