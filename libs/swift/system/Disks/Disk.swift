internal import CDarwin.DiskArbitration
internal import DiskArbitration
public import Foundation
internal import MemberwiseInit
public import Processes

// --- [TYPES] ---------------------------------------------------------------------------

public struct Disk: Equatable, Identifiable, Sendable {
    public enum ID: Hashable, Sendable {
        case device(String)
        case volume(URL)
    }

    public struct Volume: Equatable, Sendable {
        public let name: String?
        public let path: URL?
        public let uuid: UUID?
        public let kind: String?
        public let type: String?
        public let isMountable: Bool?
        public let isNetwork: Bool?
    }

    public struct Media: Equatable, Sendable {
        public let name: String?
        public let path: String?
        public let uuid: UUID?
        public let kind: String?
        public let type: String?
        public let content: String?
        public let icon: [String: String]?
        public let size: Int?
        public let blockSize: Int?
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
    }

    public struct Device: Equatable, Sendable {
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

    @MemberwiseInit(.public) public struct Refusal: Equatable, Sendable {
        public let status: MachStatus
        public var explanation: String? = nil
        public var process: pid_t? = nil
    }

    struct Fields {
        let values: [String: Any]

        subscript<Value>(_ key: CFString) -> Value? { values[key as String] as? Value }

        func uuid(_ key: CFString) -> UUID? {
            values[key as String].flatMap { value -> CFString? in
                let value = value as CFTypeRef
                return unsafe CFGetTypeID(value) == CFUUIDGetTypeID() ? CFUUIDCreateString(nil, unsafeDowncast(value, to: CFUUID.self)) : nil
            }.flatMap { spelling in UUID(uuidString: spelling as String) }
        }
    }

    public let id: ID
    public let volume: Volume
    public let media: Media
    public let device: Device
    public let isRepairing: Bool?
    public let appearanceDate: Date?

    init?(node: String?, _ fields: Fields) {
        let volume = Volume(fields)
        switch node.map(ID.device) ?? volume.path.map(ID.volume) {
        case nil: return nil
        case let id?:
            self.id = id
            self.volume = volume
            media = Media(fields)
            device = Device(fields)
            isRepairing = fields[kDADiskDescriptionRepairRunningKey]
            appearanceDate = fields[kDADiskDescriptionAppearanceTimeKey].map { (seconds: Double) in Date(timeIntervalSinceReferenceDate: seconds) }
        }
    }
}

extension Disk.Volume {
    fileprivate init(_ fields: Disk.Fields) {
        name = fields[kDADiskDescriptionVolumeNameKey]
        path = fields[kDADiskDescriptionVolumePathKey]
        uuid = fields.uuid(kDADiskDescriptionVolumeUUIDKey)
        kind = fields[kDADiskDescriptionVolumeKindKey]
        type = fields[kDADiskDescriptionVolumeTypeKey]
        isMountable = fields[kDADiskDescriptionVolumeMountableKey]
        isNetwork = fields[kDADiskDescriptionVolumeNetworkKey]
    }
}

extension Disk.Media {
    fileprivate init(_ fields: Disk.Fields) {
        name = fields[kDADiskDescriptionMediaNameKey]
        path = fields[kDADiskDescriptionMediaPathKey]
        uuid = fields.uuid(kDADiskDescriptionMediaUUIDKey)
        kind = fields[kDADiskDescriptionMediaKindKey]
        type = fields[kDADiskDescriptionMediaTypeKey]
        content = fields[kDADiskDescriptionMediaContentKey]
        icon = fields[kDADiskDescriptionMediaIconKey]
        size = fields[kDADiskDescriptionMediaSizeKey]
        blockSize = fields[kDADiskDescriptionMediaBlockSizeKey]
        deviceNode = fields[kDADiskDescriptionMediaBSDNameKey]
        unit = fields[kDADiskDescriptionMediaBSDUnitKey]
        major = fields[kDADiskDescriptionMediaBSDMajorKey]
        minor = fields[kDADiskDescriptionMediaBSDMinorKey]
        isWhole = fields[kDADiskDescriptionMediaWholeKey]
        isLeaf = fields[kDADiskDescriptionMediaLeafKey]
        isWritable = fields[kDADiskDescriptionMediaWritableKey]
        isRemovable = fields[kDADiskDescriptionMediaRemovableKey]
        isEjectable = fields[kDADiskDescriptionMediaEjectableKey]
        isEncrypted = fields[kDADiskDescriptionMediaEncryptedKey]
        encryptionDetail = fields[kDADiskDescriptionMediaEncryptionDetailKey]
    }
}

extension Disk.Device {
    fileprivate init(_ fields: Disk.Fields) {
        vendor = fields[kDADiskDescriptionDeviceVendorKey]
        model = fields[kDADiskDescriptionDeviceModelKey]
        revision = fields[kDADiskDescriptionDeviceRevisionKey]
        guid = fields[kDADiskDescriptionDeviceGUIDKey]
        path = fields[kDADiskDescriptionDevicePathKey]
        busName = fields[kDADiskDescriptionBusNameKey]
        busPath = fields[kDADiskDescriptionBusPathKey]
        transport = fields[kDADiskDescriptionDeviceProtocolKey]
        unit = fields[kDADiskDescriptionDeviceUnitKey]
        isInternal = fields[kDADiskDescriptionDeviceInternalKey]
        isTargetDiskModeLocked = fields[kDADiskDescriptionDeviceTDMLockedKey]
    }
}

extension Disk.ID: CustomStringConvertible {
    public var description: String {
        switch self {
        case .device(let name): name
        case .volume(let url): url.path(percentEncoded: false)
        }
    }
}

extension Disk.Refusal: CustomStringConvertible {
    public var description: String {
        let reason = explanation ?? status.name
        return process.map { process in "\(reason) (process \(process))" } ?? reason
    }
}
