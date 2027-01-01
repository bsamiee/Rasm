internal import Concurrency
internal import Darwin
internal import Encoding
public import Foundation
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct MountedVolume: Hashable, Identifiable, Sendable {
    public struct ID: Hashable, Sendable {
        private let first: Int32
        private let second: Int32

        fileprivate init(_ identifier: fsid_t) { (first, second) = identifier.val }
    }

    public struct Capacity: Hashable, Sendable {
        public let totalBytes: Int64?
        public let freeBytes: Int64?
        public let availableBytes: Int64?
        public let usedBytes: Int64?
        public let quotaBytes: Int64?
        public let reservedBytes: Int64?
        public let availableBytesForImportantUsage: Int64?
        public let availableBytesForOpportunisticUsage: Int64?
    }

    public let id: ID
    public let path: URL
    public let source: String
    public let fileSystem: String
    public let subtype: UInt32
    public let owner: UserID
    public let blockSize: UInt32
    public let optimalTransferSize: Int32
    public let flags: UInt32
    public let extendedFlags: UInt32

    public init(containing path: URL) throws(DiskError) {
        let record = try Self.record(containing: path)
        self = try DiskError.catching(Self(record)) { .fileSystem(path, $0) }
    }

    private init(_ record: borrowing statfs) throws(Errno) {
        id = ID(record.f_fsid)
        path = try record.mountPoint
        source = try statfs.name(record.f_mntfromname)
        fileSystem = try statfs.name(record.f_fstypename)
        subtype = record.f_fssubtype
        owner = UserID(record.f_owner)
        blockSize = record.f_bsize
        optimalTransferSize = record.f_iosize
        flags = record.f_flags
        extendedFlags = record.f_flags_ext
    }

    public var isLocal: Bool { flags & UInt32(MNT_LOCAL) != 0 }
    public var isRemovable: Bool { flags & UInt32(MNT_REMOVABLE) != 0 }
    public var isReadOnly: Bool { flags & UInt32(MNT_RDONLY) != 0 }
    public var isAutomounted: Bool { flags & UInt32(MNT_AUTOMOUNTED) != 0 }
    public var isJournaled: Bool { flags & UInt32(MNT_JOURNALED) != 0 }
    public var ignoresOwnership: Bool { flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0 }
    public var isBrowsable: Bool { flags & UInt32(MNT_DONTBROWSE) == 0 }
    public var isRootFileSystem: Bool { flags & UInt32(MNT_ROOTFS) != 0 }
    public var isSnapshot: Bool { flags & UInt32(MNT_SNAPSHOT) != 0 }
    public var isRootDataVolume: Bool { extendedFlags & UInt32(MNT_EXT_ROOT_DATA_VOL) != 0 }
    public var isFSKit: Bool { extendedFlags & UInt32(MNT_EXT_FSKIT) != 0 }

    public static func all() throws(Errno) -> [Self] { try mounts(Self.init) }

    static func mountPoints() -> [URL]? { try? mounts { record throws(Errno) in try record.mountPoint } }

    private static func record(containing path: URL) throws(DiskError) -> statfs {
        try DiskError.checkCancellation()
        let file = try DiskError.require(path.absoluteFilePath, or: .invalidPath(path))
        var record = statfs()
        let (status, code) = unsafe file.withPlatformString { name in unsafe (statfs(name, &record), errno) }
        try DiskError.require(status == 0, .fileSystem(path, Errno(rawValue: code)))
        return record
    }

    private static func mounts<Value>(_ read: (borrowing statfs) throws(Errno) -> Value) throws(Errno) -> [Value] {
        var records: UnsafeMutablePointer<statfs>?
        let (count, code) = unsafe (getmntinfo_r_np(&records, MNT_NOWAIT), errno)
        try Errno.require(count > 0, Errno(rawValue: code))
        let base = try unsafe Errno.require(records, or: .ioError)
        defer { unsafe free(base) }
        let buffer = unsafe UnsafeBufferPointer(start: base, count: Int(count))
        let table = unsafe buffer.span
        return try table.indices.map { index throws(Errno) in try read(table[index]) }
    }

    private func confirm(containing location: URL) throws(DiskError) {
        let record = try Self.record(containing: location)
        try DiskError.require(ID(record.f_fsid) == id, .absent(.volume(path)))
        let root = try DiskError.catching(record.mountPoint) { .fileSystem(location, $0) }
        let origin = try DiskError.catching(statfs.name(record.f_mntfromname)) { .fileSystem(location, $0) }
        try DiskError.require(root == path && origin == source, .absent(.volume(path)))
    }

    public func disk() throws(DiskError) -> Disk { try disk(containing: path) }

    fileprivate func disk(containing location: URL) throws(DiskError) -> Disk {
        let selection = try Disk(mountedAt: path)
        try confirm(containing: location)
        return selection
    }

    public func resourceValues(forKeys keys: Set<URLResourceKey>) throws(DiskError) -> URLResourceValues {
        try DiskError.checkCancellation()
        var url = path
        url.removeAllCachedResourceValues()
        let values = try DiskError.catching(url.resourceValues(forKeys: keys)) { (failure: any Error) in .resourceValues(path, failure as NSError) }
        try confirm(containing: path)
        return values
    }

    public func capacity() throws(DiskError) -> Capacity {
        let values = try resourceValues(forKeys: [.volumeSupportsVolumeSizesKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityForOpportunisticUsageKey])
        let directory = try DiskError.require(path.absoluteFilePath, or: .invalidPath(path))
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_FSID)
        let sizes = ATTR_VOL_SIZE | ATTR_VOL_SPACEFREE | ATTR_VOL_SPACEAVAIL | ATTR_VOL_SPACEUSED
        request.volattr = ATTR_VOL_INFO | UInt32(sizes | ATTR_VOL_QUOTA_SIZE | ATTR_VOL_RESERVED_SIZE)
        var reply = (length: UInt32(), fields: attribute_set_t(), identifier: fsid_t(), total: off_t(), free: off_t(), available: off_t(), used: off_t(), quota: off_t(), reserved: off_t())
        let size = MemoryLayout.size(ofValue: reply)
        let options = UInt32(FSOPT_PACK_INVAL_ATTRS | FSOPT_REPORT_FULLSIZE)
        let (status, code) = unsafe directory.withPlatformString { name in unsafe (getattrlist(name, &request, &reply, size, options), errno) }
        try DiskError.require(status == 0, .fileSystem(path, Errno(rawValue: code)))
        try DiskError.require(reply.length == size && reply.fields.commonattr & UInt32(ATTR_CMN_FSID) != 0, .fileSystem(path, .ioError))
        try DiskError.require(ID(reply.identifier) == id, .absent(.volume(path)))
        let reported = values.volumeSupportsVolumeSizes == false ? reply.fields.volattr & ~UInt32(sizes) : reply.fields.volattr
        func bytes(_ field: Int32, _ value: off_t) -> Int64? { reported & UInt32(field) == 0 ? nil : value }
        return Capacity(
            totalBytes: bytes(ATTR_VOL_SIZE, reply.total), freeBytes: bytes(ATTR_VOL_SPACEFREE, reply.free), availableBytes: bytes(ATTR_VOL_SPACEAVAIL, reply.available),
            usedBytes: bytes(ATTR_VOL_SPACEUSED, reply.used), quotaBytes: bytes(ATTR_VOL_QUOTA_SIZE, reply.quota), reservedBytes: bytes(ATTR_VOL_RESERVED_SIZE, reply.reserved),
            availableBytesForImportantUsage: values.volumeAvailableCapacityForImportantUsage, availableBytesForOpportunisticUsage: values.volumeAvailableCapacityForOpportunisticUsage)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Disk {
    public init(containing path: URL) throws(DiskError) { self = try MountedVolume(containing: path).disk(containing: path) }

    public func mountedVolume() throws(DiskError) -> MountedVolume? {
        try DiskError.checkCancellation()
        let current = try refreshed()
        return try current.volume.path.map { path throws(DiskError) in
            let mount = try MountedVolume(containing: path)
            try current.confirm(mount.disk())
            return mount
        }
    }
}

extension statfs {
    fileprivate static func name<Field: BitwiseCopyable>(_ field: borrowing Field) throws(Errno) -> String {
        try withUnsafeBytes(of: field) { bytes throws(Errno) in
            let end = try unsafe Errno.require(bytes.firstIndex(of: 0), or: .fileNameTooLong)
            return try unsafe Errno.require(String(validating: bytes[..<end], as: UTF8.self), or: .illegalByteSequence)
        }
    }

    fileprivate var mountPoint: URL {
        get throws(Errno) {
            let path = try Self.name(f_mntonname)
            try Errno.require(FilePath(path).isAbsolute, .invalidArgument)
            return URL(filePath: path, directoryHint: .isDirectory)
        }
    }
}
