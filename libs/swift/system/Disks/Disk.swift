internal import CDarwin.DiskArbitration
internal import CoreFoundation
internal import DiskArbitration
internal import Encoding
public import Foundation
internal import IOKit
internal import MemberwiseInit
public import Processes
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct Disk: Hashable, Identifiable, Sendable {
    public enum ID: Hashable, Sendable {
        case device(String)
        case volume(URL)
    }

    public struct Volume: Hashable, Sendable {
        public let name: String?
        public let path: URL?
        public let uuid: UUID?
        public let kind: String?
        public let type: String?

        public let isMountable: Bool?
        public let isNetwork: Bool?
    }

    public struct Media: Hashable, Sendable {
        public let name: String?
        public let path: String?
        public let uuid: UUID?
        public let kind: String?
        public let type: String?
        public let content: String?
        public let icon: [String: String]?

        public let size: UInt64?
        public let blockSize: UInt64?

        public let deviceNode: String?
        public let unit: Int?
        public let major: Int?
        public let minor: Int?

        public let isWhole: Bool?
        public let isLeaf: Bool?
        public let isWritable: Bool?
        public let isRemovable: Bool?
        public let isEjectable: Bool?
        public let isEncrypted: Bool?
        public let encryptionDetail: Int?

        public var iconBundleIdentifier: String? { icon?[kCFBundleIdentifierKey as String] }
        public var iconResourceFile: String? { icon?[kIOBundleResourceFileKey] }
    }

    public struct Device: Hashable, Sendable {
        public let vendor: String?
        public let model: String?
        public let revision: String?
        public let guid: Data?

        public let path: String?
        public let busName: String?
        public let busPath: String?
        public let transport: String?
        public let unit: Int?

        public let isInternal: Bool?
        public let isTargetDiskModeLocked: Bool?
    }

    public enum Property: Hashable, Sendable {
        case string(String)
        case bool(Bool)
        case integer(Int128)
        case real(Double)
        case data(Data)
        case date(Date)
        case array([Self])
        case dictionary([String: Self])

        fileprivate static func decode(_ value: Any) -> Self? {
            switch value {
            case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): return .bool(number.boolValue)
            case let number as NSNumber where CFNumberIsFloatType(number): return decodedProperty(number, as: Double.self).map(Self.real)
            case let number as NSNumber: return decodedProperty(number, as: Int128.self).map(Self.integer)
            case let text as String: return .string(text)
            case let bytes as Data: return .data(bytes)
            case let date as Date: return .date(date)
            case let items as [Any]:
                let decoded = items.compactMap(decode)
                return decoded.count == items.count ? .array(decoded) : nil
            case let items as [String: Any]:
                let decoded = items.compactMapValues(decode)
                return decoded.count == items.count ? .dictionary(decoded) : nil
            default: return nil
            }
        }
    }

    @MemberwiseInit(.public) public struct Refusal: Hashable, Sendable {
        @CaseDescription public enum Reason: CaseIterable, Hashable, Sendable {
            case success
            case error
            case busy
            case badArgument
            case exclusiveAccess
            case noResources
            case notFound
            case notMounted
            case notPermitted
            case notPrivileged
            case notReady
            case notWritable
            case unsupported

            public var status: MachStatus {
                let code =
                    switch self {
                    case .success: kDAReturnSuccess
                    case .error: kDAReturnError
                    case .busy: kDAReturnBusy
                    case .badArgument: kDAReturnBadArgument
                    case .exclusiveAccess: kDAReturnExclusiveAccess
                    case .noResources: kDAReturnNoResources
                    case .notFound: kDAReturnNotFound
                    case .notMounted: kDAReturnNotMounted
                    case .notPermitted: kDAReturnNotPermitted
                    case .notPrivileged: kDAReturnNotPrivileged
                    case .notReady: kDAReturnNotReady
                    case .notWritable: kDAReturnNotWritable
                    case .unsupported: kDAReturnUnsupported
                    }
                return MachStatus(DAReturn(truncatingIfNeeded: code))
            }
        }

        public let status: MachStatus
        public var explanation: String? = nil
        public var process: pid_t? = nil
    }

    struct Fields {
        let values: [String: Any]
        var observed: Set<String> = []
        var paths: [String: any PartialKeyPath<Disk> & Sendable]?
        private(set) var hasReading = false
        private(set) var invalidChange = false

        static func integer<Word: FixedWidthInteger>(_ value: Any) -> Word? {
            (value as? NSNumber).flatMap { number in CFGetTypeID(number) == CFNumberGetTypeID() && !CFNumberIsFloatType(number) ? decodedProperty(number, as: Word.self) : nil }
        }

        mutating func read<Value>(_ key: CFString, at path: @autoclosure () -> any KeyPath<Disk, Value?> & Sendable, as convert: (Any) -> Value? = { value in decodedProperty(value) }) -> Value? {
            let key = key as String
            let raw = values[key]
            let value = raw.flatMap(convert)
            hasReading = hasReading || value != nil
            let changed = observed.contains(key)
            invalidChange = invalidChange || (changed && raw != nil && value == nil)
            paths?[key] = changed ? path() : nil
            return value
        }

        mutating func readFSKitProperties() -> [String: Property] {
            let prefix = kDADiskDescriptionFSKitPrefix as String
            let properties: [String: Property] = values.compactMapKeyedValues { key, value in key.hasPrefix(prefix) ? Property.decode(value) : nil }
            hasReading = hasReading || !properties.isEmpty
            let changed = observed.lazy.filter { $0.hasPrefix(prefix) }
            invalidChange = invalidChange || changed.contains { values[$0] != nil && properties[$0] == nil }
            paths?.merge(changed.map { key -> (String, any PartialKeyPath<Disk> & Sendable) in (key, \Disk.fsKitProperties[key]) }) { _, path in path }
            return properties
        }
    }

    public let id: ID
    public let volume: Volume
    public let media: Media
    public let device: Device
    public let fsKitProperties: [String: Property]
    public let isRepairing: Bool?
    public let appearanceDate: Date?

    init?(node: String?, _ fields: inout Fields) {
        volume = Volume(&fields)
        media = Media(&fields)
        device = Device(&fields)
        fsKitProperties = fields.readFSKitProperties()
        isRepairing = fields.read(kDADiskDescriptionRepairRunningKey, at: \Disk.isRepairing)
        appearanceDate = fields.read(kDADiskDescriptionAppearanceTimeKey, at: \Disk.appearanceDate) { seconds in
            decodedProperty(seconds, as: Double.self).map(Date.init(timeIntervalSinceReferenceDate:))
        }
        let path = volume.path
        switch (ID(node: node, mountedAt: path), media.deviceNode) {
        case (.device(let node)?, let reported?) where node != reported: return nil
        case (let id?, _) where fields.hasReading && !fields.invalidChange: self.id = id
        default: return nil
        }
    }

    func confirm(_ current: Disk) throws(DiskError) {
        func agrees<each Value: Equatable>(_ paths: repeat KeyPath<Disk, (each Value)?>) throws(DiskError) -> Bool {
            var complete = true
            for path in repeat each paths {
                complete =
                    switch (self[keyPath: path], current[keyPath: path]) {
                    case (let held?, let found?) where held != found: throw .absent(id)
                    case (.some, nil): false
                    default: complete
                    }
            }
            return complete
        }
        try DiskError.require(id == current.id, .absent(id))
        let common = try agrees(\.media.uuid, \.volume.uuid, \.appearanceDate, \.media.major, \.media.minor)
        let numbers = media.major != nil && media.minor != nil
        let sufficient =
            switch id {
            case .device:
                try agrees(\.device.guid, \.media.path, \.media.deviceNode, \.media.isWhole) && (media.uuid != nil || volume.uuid != nil || (media.path != nil && (device.guid != nil || numbers)))
            case .volume: try agrees(\.volume.kind, \.volume.isNetwork) && volume.kind != nil && volume.isNetwork != nil && numbers
            }
        try DiskError.require(common && sufficient, .unreadable(id))
    }
}

extension Disk.Volume {
    fileprivate init(_ fields: inout Disk.Fields) {
        name = fields.read(kDADiskDescriptionVolumeNameKey, at: \Disk.volume.name)
        path = fields.read(kDADiskDescriptionVolumePathKey, at: \Disk.volume.path)
        uuid = fields.read(kDADiskDescriptionVolumeUUIDKey, at: \Disk.volume.uuid, as: identifier)
        kind = fields.read(kDADiskDescriptionVolumeKindKey, at: \Disk.volume.kind)
        type = fields.read(kDADiskDescriptionVolumeTypeKey, at: \Disk.volume.type)
        isMountable = fields.read(kDADiskDescriptionVolumeMountableKey, at: \Disk.volume.isMountable)
        isNetwork = fields.read(kDADiskDescriptionVolumeNetworkKey, at: \Disk.volume.isNetwork)
    }
}

extension Disk.Media {
    fileprivate init(_ fields: inout Disk.Fields) {
        name = fields.read(kDADiskDescriptionMediaNameKey, at: \Disk.media.name)
        path = fields.read(kDADiskDescriptionMediaPathKey, at: \Disk.media.path)
        uuid = fields.read(kDADiskDescriptionMediaUUIDKey, at: \Disk.media.uuid, as: identifier)
        kind = fields.read(kDADiskDescriptionMediaKindKey, at: \Disk.media.kind)
        type = fields.read(kDADiskDescriptionMediaTypeKey, at: \Disk.media.type)
        content = fields.read(kDADiskDescriptionMediaContentKey, at: \Disk.media.content)
        icon = fields.read(kDADiskDescriptionMediaIconKey, at: \Disk.media.icon) { value in
            (value as? [String: Any]).flatMap { fields in
                let names = fields.compactMapValues { $0 as? String }
                return fields.isEmpty || !names.isEmpty ? names : nil
            }
        }
        size = fields.read(kDADiskDescriptionMediaSizeKey, at: \Disk.media.size, as: Disk.Fields.integer)
        blockSize = fields.read(kDADiskDescriptionMediaBlockSizeKey, at: \Disk.media.blockSize, as: Disk.Fields.integer)
        deviceNode = fields.read(kDADiskDescriptionMediaBSDNameKey, at: \Disk.media.deviceNode)
        unit = fields.read(kDADiskDescriptionMediaBSDUnitKey, at: \Disk.media.unit, as: Disk.Fields.integer)
        major = fields.read(kDADiskDescriptionMediaBSDMajorKey, at: \Disk.media.major, as: Disk.Fields.integer)
        minor = fields.read(kDADiskDescriptionMediaBSDMinorKey, at: \Disk.media.minor, as: Disk.Fields.integer)
        isWhole = fields.read(kDADiskDescriptionMediaWholeKey, at: \Disk.media.isWhole)
        isLeaf = fields.read(kDADiskDescriptionMediaLeafKey, at: \Disk.media.isLeaf)
        isWritable = fields.read(kDADiskDescriptionMediaWritableKey, at: \Disk.media.isWritable)
        isRemovable = fields.read(kDADiskDescriptionMediaRemovableKey, at: \Disk.media.isRemovable)
        isEjectable = fields.read(kDADiskDescriptionMediaEjectableKey, at: \Disk.media.isEjectable)
        isEncrypted = fields.read(kDADiskDescriptionMediaEncryptedKey, at: \Disk.media.isEncrypted)
        encryptionDetail = fields.read(kDADiskDescriptionMediaEncryptionDetailKey, at: \Disk.media.encryptionDetail, as: Disk.Fields.integer)
    }
}

extension Disk.Device {
    fileprivate init(_ fields: inout Disk.Fields) {
        vendor = fields.read(kDADiskDescriptionDeviceVendorKey, at: \Disk.device.vendor)
        model = fields.read(kDADiskDescriptionDeviceModelKey, at: \Disk.device.model)
        revision = fields.read(kDADiskDescriptionDeviceRevisionKey, at: \Disk.device.revision)
        guid = fields.read(kDADiskDescriptionDeviceGUIDKey, at: \Disk.device.guid)
        path = fields.read(kDADiskDescriptionDevicePathKey, at: \Disk.device.path)
        busName = fields.read(kDADiskDescriptionBusNameKey, at: \Disk.device.busName)
        busPath = fields.read(kDADiskDescriptionBusPathKey, at: \Disk.device.busPath)
        transport = fields.read(kDADiskDescriptionDeviceProtocolKey, at: \Disk.device.transport)
        unit = fields.read(kDADiskDescriptionDeviceUnitKey, at: \Disk.device.unit, as: Disk.Fields.integer)
        isInternal = fields.read(kDADiskDescriptionDeviceInternalKey, at: \Disk.device.isInternal)
        isTargetDiskModeLocked = fields.read(kDADiskDescriptionDeviceTDMLockedKey, at: \Disk.device.isTargetDiskModeLocked)
    }
}

extension Disk.ID: CustomStringConvertible {
    static func isDeviceNode(_ name: String) -> Bool { !name.utf8.contains(0) && FilePath.Component(name).map { $0.kind == .regular && $0.string == name } == true }

    var target: Self {
        get throws(DiskError) {
            switch self {
            case .device(let name): try DiskError.require(Self(node: name, mountedAt: nil), or: .unreadable(self))
            case .volume(let url): try DiskError.require(Self(node: nil, mountedAt: url), or: .invalidPath(url))
            }
        }
    }

    init?(node: String?, mountedAt path: @autoclosure () -> URL?) {
        let identity: Self? =
            switch node {
            case let name? where !name.isEmpty: Self.isDeviceNode(name) ? .device(name) : nil
            default: path()?.absoluteFilePath.flatMap { URL(filePath: $0, directoryHint: .isDirectory) }.map(Self.volume)
            }
        switch identity {
        case let id?: self = id
        case nil: return nil
        }
    }

    public var description: String {
        switch self {
        case .device(let name): name
        case .volume(let url): url.path(percentEncoded: false)
        }
    }
}

extension Disk.Refusal: CustomStringConvertible {
    public init(_ reason: Reason, explanation: String? = nil) { self.init(status: reason.status, explanation: explanation) }

    init(_ dissenter: DADissenter) {
        self.init(status: MachStatus(DADissenterGetStatus(dissenter)), explanation: DADissenterGetStatusString(dissenter) as String?, reporting: DADissenterGetProcessID(dissenter))
    }

    init(status: MachStatus, explanation: String?, reporting process: pid_t) { self.init(status: status, explanation: explanation, process: process > 0 ? process : nil) }

    public var reason: Reason? { Reason.allCases.first { $0.status == status } }

    public var description: String {
        let message = explanation ?? reason?.description ?? status.name
        return process.map { process in "\(message) (process \(process))" } ?? message
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL { var absoluteFilePath: FilePath? { FilePath(self).flatMap { path in path.isAbsolute ? path : nil } } }

private func identifier(_ value: Any) -> UUID? {
    let value = value as CFTypeRef
    return unsafe CFGetTypeID(value) == CFUUIDGetTypeID() ? UUID(unsafeDowncast(value, to: CFUUID.self)) : nil
}
