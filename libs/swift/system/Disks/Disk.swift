internal import CDarwin.DiskArbitration
internal import DiskArbitration
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import Processes
internal import System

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
        var observed: Set<String> = []
        private(set) var paths: [String: any PartialKeyPath<Disk> & Sendable] = [:]

        mutating func read<Value>(_ key: CFString, at path: @autoclosure () -> any KeyPath<Disk, Value?> & Sendable, as convert: (Any) -> Value? = { value in value as? Value }) -> Value? {
            let key = key as String
            paths[key] = observed.contains(key) ? path() : nil
            return values[key].flatMap(convert)
        }
    }

    public let id: ID
    public let volume: Volume
    public let media: Media
    public let device: Device
    public let isRepairing: Bool?
    public let appearanceDate: Date?

    init?(node: String?, _ fields: inout Fields) {
        let volume = Volume(&fields)
        switch fields.values.isEmpty ? nil : ID(node: node, mountedAt: volume.path) {
        case nil: return nil
        case let id?:
            self.id = id
            self.volume = volume
            media = Media(&fields)
            device = Device(&fields)
            isRepairing = fields.read(kDADiskDescriptionRepairRunningKey, at: \Disk.isRepairing)
            appearanceDate = fields.read(kDADiskDescriptionAppearanceTimeKey, at: \Disk.appearanceDate) { seconds in (seconds as? Double).map(Date.init(timeIntervalSinceReferenceDate:)) }
        }
    }

    // --- [IDENTITY]

    private var evidence: [PartialKeyPath<Disk>: AnyHashable] {
        let facts: [PartialKeyPath<Disk>: AnyHashable?] = [
            \.media.uuid: media.uuid, \.volume.uuid: volume.uuid, \.device.guid: device.guid, \.media.path: media.path, \.media.deviceNode: media.deviceNode, \.media.major: media.major,
            \.media.minor: media.minor, \.media.isWhole: media.isWhole, \.appearanceDate: appearanceDate, \.volume.kind: volume.kind, \.volume.isNetwork: volume.isNetwork
        ]
        return facts.compactMapValues(\.self)
    }

    func confirm(_ current: Disk) throws(DiskError) {
        let (recorded, read) = (evidence, current.evidence)
        let matching = Set(recorded.filter { fact, value in read[fact] == value }.keys)
        let identifiers: Set<PartialKeyPath<Disk>> = [\.media.uuid, \.volume.uuid, \.device.guid]
        let proofs: [Set<PartialKeyPath<Disk>>] =
            switch id {
            case .device where identifiers.isDisjoint(with: recorded.keys): [[\.media.path, \.media.major, \.media.minor]]
            case .device: [[\.media.uuid], [\.volume.uuid], [\.device.guid, \.media.path]]
            case .volume: [Set(recorded.keys).union([\.volume.kind, \.volume.isNetwork, \.media.major, \.media.minor])]
            }
        let isContradicted = recorded.contains { fact, value in read[fact].map { answer in answer != value } ?? false }
        try DiskError.require(id == current.id && !isContradicted, .absent(id))
        try DiskError.require(proofs.contains { proof in matching.isSuperset(of: proof) }, .unreadable(id))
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
        icon = fields.read(kDADiskDescriptionMediaIconKey, at: \Disk.media.icon)
        size = fields.read(kDADiskDescriptionMediaSizeKey, at: \Disk.media.size)
        blockSize = fields.read(kDADiskDescriptionMediaBlockSizeKey, at: \Disk.media.blockSize)
        deviceNode = fields.read(kDADiskDescriptionMediaBSDNameKey, at: \Disk.media.deviceNode)
        unit = fields.read(kDADiskDescriptionMediaBSDUnitKey, at: \Disk.media.unit)
        major = fields.read(kDADiskDescriptionMediaBSDMajorKey, at: \Disk.media.major)
        minor = fields.read(kDADiskDescriptionMediaBSDMinorKey, at: \Disk.media.minor)
        isWhole = fields.read(kDADiskDescriptionMediaWholeKey, at: \Disk.media.isWhole)
        isLeaf = fields.read(kDADiskDescriptionMediaLeafKey, at: \Disk.media.isLeaf)
        isWritable = fields.read(kDADiskDescriptionMediaWritableKey, at: \Disk.media.isWritable)
        isRemovable = fields.read(kDADiskDescriptionMediaRemovableKey, at: \Disk.media.isRemovable)
        isEjectable = fields.read(kDADiskDescriptionMediaEjectableKey, at: \Disk.media.isEjectable)
        isEncrypted = fields.read(kDADiskDescriptionMediaEncryptedKey, at: \Disk.media.isEncrypted)
        encryptionDetail = fields.read(kDADiskDescriptionMediaEncryptionDetailKey, at: \Disk.media.encryptionDetail)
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
        unit = fields.read(kDADiskDescriptionDeviceUnitKey, at: \Disk.device.unit)
        isInternal = fields.read(kDADiskDescriptionDeviceInternalKey, at: \Disk.device.isInternal)
        isTargetDiskModeLocked = fields.read(kDADiskDescriptionDeviceTDMLockedKey, at: \Disk.device.isTargetDiskModeLocked)
    }
}

extension Disk.ID: CustomStringConvertible {
    init?(node: String?, mountedAt path: URL?) {
        switch node.map(Self.device) ?? path?.mountPoint.flatMap({ path in URL(filePath: path, directoryHint: .isDirectory) }).map(Self.volume) {
        case nil: return nil
        case let id?: self = id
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
    init(status: MachStatus, explanation: String?, reporting process: pid_t) { self.init(status: status, explanation: explanation, process: process > 0 ? process : nil) }

    public var description: String {
        let reason = explanation ?? status.name
        return process.map { process in "\(reason) (process \(process))" } ?? reason
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL { var mountPoint: FilePath? { FilePath(self).flatMap { path in path.isAbsolute ? path : nil } } }

private func identifier(_ value: Any) -> UUID? {
    let value = value as CFTypeRef
    return unsafe CFGetTypeID(value) == CFUUIDGetTypeID() ? UUID(unsafeDowncast(value, to: CFUUID.self)) : nil
}
