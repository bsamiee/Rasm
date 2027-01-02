internal import Darwin
internal import DiskArbitration
internal import Encoding
internal import Foundation
internal import IOKit
internal import IOKit.storage
internal import IdentifiedCollections
public import Processes
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Disk.Media {
    public struct Entry: Hashable, Identifiable, Sendable {
        public enum Relation: Sendable {
            case ancestors
            case descendants

            fileprivate var options: IOOptionBits {
                switch self {
                case .ancestors: IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
                case .descendants: IOOptionBits(kIORegistryIterateRecursively)
                }
            }
        }

        public let id: UInt64
        public let deviceNode: String?
        public let className: String
        public let isWhole: Bool
        public let isLeaf: Bool

        public init(registryID: UInt64) throws(Errno) { try self.init(RegistryObject(matching: IORegistryEntryIDMatching(registryID))) }

        fileprivate init(_ service: borrowing RegistryObject) throws(Errno) {
            var identity: UInt64 = 0
            let status = unsafe IORegistryEntryGetRegistryEntryID(service.object, &identity)
            try RegistryObject.requireSuccess(status)
            try Errno.require(identity != 0, .ioError)
            id = identity
            deviceNode = try RegistryObject.deviceNode(service[kIOBSDNameKey])
            className = try unsafe Errno.require(IOObjectCopyClass(service.object)?.takeRetainedValue() as String?, or: .ioError)
            isWhole = try Errno.require(service[kIOMediaWholeKey].flatMap { decodedProperty($0, as: Bool.self) }, or: .ioError)
            isLeaf = try Errno.require(service[kIOMediaLeafKey].flatMap { decodedProperty($0, as: Bool.self) }, or: .ioError)
        }

        public func related(_ relation: Relation) throws(Errno) -> [Self] {
            let service = try RegistryObject(matching: IORegistryEntryIDMatching(id))
            let entries = try service.media(relation, read: Self.init)
            return IdentifiedArray(entries, uniquingIDsWith: { first, _ in first }).elements
        }

        public func characteristics() throws(Errno) -> (interconnect: String?, location: String?, mediumType: String?) {
            let service = try RegistryObject(matching: IORegistryEntryIDMatching(id))
            func properties(_ key: String) -> [String: Any]? {
                unsafe IORegistryEntrySearchCFProperty(service.object, kIOServicePlane, key as CFString, kCFAllocatorDefault, Relation.ancestors.options) as? [String: Any]
            }
            let connection = properties(kIOPropertyProtocolCharacteristicsKey)
            return (
                connection?[kIOPropertyPhysicalInterconnectTypeKey] as? String, connection?[kIOPropertyPhysicalInterconnectLocationKey] as? String,
                properties(kIOPropertyDeviceCharacteristicsKey)?[kIOPropertyMediumTypeKey] as? String
            )
        }

        public func disk() throws(DiskError) -> Disk? {
            try deviceNode.map { name throws(DiskError) in
                let target = Disk.ID.device(name)
                let service = try DiskError.catching(RegistryObject(matching: IORegistryEntryIDMatching(id))) { .registry(target, $0) }
                let arbitration = Disk.system
                let session = try arbitration.session()
                let handle = try DiskError.require(DADiskCreateFromIOMedia(nil, session, service.object), or: .unreadable(target))
                let disk = try arbitration.disk(handle, of: target)
                let current = try DiskError.require(RegistryObject(taking: DADiskCopyIOMedia(handle)), or: .absent(target))
                try DiskError.require(disk.id == target && IOObjectIsEqualTo(service.object, current.object) != 0, .absent(target))
                try DiskError.catching(disk.requireMedia { service[$0] }) { .registry(target, $0) }
                return disk
            }
        }
    }
}

private struct RegistryObject: ~Copyable {
    let object: io_object_t

    init?(taking object: io_object_t) {
        switch object {
        case IO_OBJECT_NULL: return nil
        default: self.object = object
        }
    }

    init(matching query: CFMutableDictionary?) throws(Errno) {
        let matching = try Errno.require(query, or: .noMemory)
        let service = try Errno.require(Self(taking: IOServiceGetMatchingService(kIOMainPortDefault, matching)), or: .noSuchAddressOrDevice)
        try Errno.require(service.isMedia, .noSuchAddressOrDevice)
        self = consume service
    }

    deinit { _ = IOObjectRelease(object) }

    var isMedia: Bool { unsafe IOObjectConformsTo(object, kIOMediaClass) != 0 }

    subscript(key: String) -> Any? { unsafe IORegistryEntryCreateCFProperty(object, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }

    static func deviceNode(_ value: Any?) throws(Errno) -> String? {
        switch value {
        case nil: nil
        case let name as String where Disk.ID.isDeviceNode(name): name
        default: throw .ioError
        }
    }

    static func requireSuccess(_ status: kern_return_t) throws(Errno) {
        switch status {
        case KERN_SUCCESS: return
        case kIOReturnNoDevice, kIOReturnNotFound, kIOReturnNotAttached, kIOReturnNoMedia: throw .noSuchAddressOrDevice
        case kIOReturnNoMemory, KERN_RESOURCE_SHORTAGE: throw .noMemory
        case kIOReturnNotPrivileged, kIOReturnNotPermitted: throw .permissionDenied
        case kIOReturnBadArgument, KERN_INVALID_ARGUMENT: throw .invalidArgument
        case kIOReturnBusy: throw .resourceBusy
        case kIOReturnTimeout: throw .timedOut
        case kIOReturnNoResources, kIOReturnNotReady: throw .resourceTemporarilyUnavailable
        default: throw .ioError
        }
    }

    func media<Value>(_ relation: Disk.Media.Entry.Relation, read: (borrowing RegistryObject) throws(Errno) -> Value) throws(Errno) -> [Value] {
        var cursor: io_iterator_t = IO_OBJECT_NULL
        let status = unsafe IORegistryEntryCreateIterator(object, kIOServicePlane, relation.options, &cursor)
        let iterator = Self(taking: cursor)
        try Self.requireSuccess(status)
        let owner = try Errno.require(consume iterator, or: .ioError)
        let objects = sequence(state: owner.object) { IOIteratorNext($0) }.lazy.prefix { $0 != IO_OBJECT_NULL }
        let values = try objects.map { handle throws(Errno) -> Value? in
            let entry = try Errno.require(Self(taking: handle), or: .ioError)
            return try entry.isMedia ? read(entry) : nil
        }
        try Errno.require(IOIteratorIsValid(owner.object) != 0, .resourceTemporarilyUnavailable)
        return values.compactMap(\.self)
    }

    static func media(named name: String) throws(Errno) -> [[String: Any]] {
        let root = try unsafe Self(matching: IOBSDNameMatching(kIOMainPortDefault, 0, name))
        let keys = [kIOBSDNameKey, kIOBSDMajorKey, kIOBSDMinorKey, kIOMediaUUIDKey]
        let identity = Dictionary(uniqueKeysWithValues: keys.compactMap { key in root[key].map { (key, $0) } })
        return try [identity] + root.media(.descendants) { entry in entry[kIOBSDNameKey].map { [kIOBSDNameKey: $0] } ?? [:] }
    }
}

extension Disk.Approval {
    struct Inquiry {
        var media: (String) throws(Errno) -> [[String: Any]] = RegistryObject.media(named:)
        var processes: (ProcessInstance.Scope) throws(Errno) -> [ProcessInstance] = { scope throws(Errno) in try ProcessInstance.all(in: scope) }
        var current: () throws(Errno) -> ProcessInstance = ProcessInstance.current
        var name: (ProcessInstance) -> String? = { try? $0.name() }

        private func nodes(of disk: Disk) throws(Errno) -> [FilePath] {
            let root = try Errno.require(disk.media.deviceNode, or: .noSuchAddressOrDevice)
            try Errno.require(Disk.ID.isDeviceNode(root) && disk.id == .device(root) && disk.media.major != nil && disk.media.minor != nil, .noSuchAddressOrDevice)
            let entries = try media(root)
            try disk.requireMedia { entries.first?[$0] }
            let names = try entries.map { entry throws(Errno) in try RegistryObject.deviceNode(entry[kIOBSDNameKey]) }
            let directory = FilePath(_PATH_DEV)
            return IdentifiedArray(names.compactMap(\.self), id: \.self, uniquingIDsWith: { first, _ in first }).flatMap { node in [directory.appending(node), directory.appending("r\(node)")] }
        }

        func holders(of approval: Disk.Approval) throws(Errno) -> [ProcessInstance] {
            let queries: [ProcessInstance.Scope] =
                switch approval {
                case .mount: []
                case .unmount(let disk): [.opening(try Errno.require(disk.volume.path?.absoluteFilePath, or: .invalidArgument), isVolume: true, countingWatchers: false)]
                case .eject(let disk): try nodes(of: disk).map { .opening($0, countingWatchers: false) }
                }
            return IdentifiedArray(try queries.map(processes).joined(), id: \.self, uniquingIDsWith: { first, _ in first }).elements
        }

        func refusal(for approval: Disk.Approval) -> Disk.Refusal? {
            do throws(Errno) {
                let holders = try holders(of: approval)
                let held: Set<ProcessInstance> = holders.isEmpty ? [] : Set(try processes(.group(of: current()))).intersection(holders)
                let names = Set(held.lazy.compactMap(name).filter { !$0.isEmpty }).sorted()
                return held.isEmpty ? nil : Disk.Refusal(.busy, explanation: names.isEmpty ? nil : names.joined(separator: ", "))
            } catch { return Disk.Refusal(.error, explanation: error.description) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Disk {
    public func mediaEntry() throws(DiskError) -> Media.Entry? {
        switch id {
        case .volume: return nil
        case .device:
            let arbitration = Self.system
            let session = try arbitration.session()
            let handle = try arbitration.confirmed(self, in: session)
            let service = try DiskError.require(RegistryObject(taking: DADiskCopyIOMedia(handle)), or: .absent(id))
            do throws(Errno) {
                try Errno.require(service.isMedia, .noSuchAddressOrDevice)
                try requireMedia { service[$0] }
                return try Media.Entry(service)
            } catch { throw .registry(id, error) }
        }
    }

    fileprivate func requireMedia(_ property: (String) -> Any?) throws(Errno) {
        let name = try Errno.require(property(kIOBSDNameKey) as? String, or: .noSuchAddressOrDevice)
        try Errno.require(!name.isEmpty && id == .device(name) && name == media.deviceNode, .noSuchAddressOrDevice)
        func number(_ key: String) throws(Errno) -> Int {
            try Errno.require(property(key).flatMap { decodedProperty($0, as: Int.self, allowingFloatingPointIntegers: false) }, or: .noSuchAddressOrDevice)
        }
        let numbers = try (number(kIOBSDMajorKey), number(kIOBSDMinorKey))
        try Errno.require(numbers.0 == media.major && numbers.1 == media.minor, .noSuchAddressOrDevice)
        try Errno.require(media.uuid == nil || (property(kIOMediaUUIDKey) as? String).flatMap(UUID.init(uuidString:)) == media.uuid, .noSuchAddressOrDevice)
    }
}

extension Disk.Approval {
    public var refusalWhileHeld: Disk.Refusal? { Inquiry().refusal(for: self) }

    public func holders() throws(Errno) -> [ProcessInstance] { try Inquiry().holders(of: self) }
}
