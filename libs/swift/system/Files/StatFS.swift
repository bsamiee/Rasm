internal import Darwin
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct StatFS: Equatable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct MountFlags: OptionSet, Hashable, Sendable {
        public let rawValue: UInt32

        public static let readOnly = Self(rawValue: UInt32(MNT_RDONLY))
        public static let synchronous = Self(rawValue: UInt32(MNT_SYNCHRONOUS))
        public static let noExec = Self(rawValue: UInt32(MNT_NOEXEC))
        public static let noSuid = Self(rawValue: UInt32(MNT_NOSUID))
        public static let noDev = Self(rawValue: UInt32(MNT_NODEV))
        public static let union = Self(rawValue: UInt32(MNT_UNION))
        public static let asynchronous = Self(rawValue: UInt32(MNT_ASYNC))
        public static let contentProtection = Self(rawValue: UInt32(MNT_CPROTECT))
        public static let exported = Self(rawValue: UInt32(MNT_EXPORTED))
        public static let removable = Self(rawValue: UInt32(MNT_REMOVABLE))
        public static let quarantine = Self(rawValue: UInt32(MNT_QUARANTINE))
        public static let local = Self(rawValue: UInt32(MNT_LOCAL))
        public static let quota = Self(rawValue: UInt32(MNT_QUOTA))
        public static let rootFileSystem = Self(rawValue: UInt32(MNT_ROOTFS))
        public static let volumeFileSystem = Self(rawValue: UInt32(MNT_DOVOLFS))
        public static let doNotBrowse = Self(rawValue: UInt32(MNT_DONTBROWSE))
        public static let ignoreOwnership = Self(rawValue: UInt32(MNT_IGNORE_OWNERSHIP))
        public static let automated = Self(rawValue: UInt32(MNT_AUTOMOUNTED))
        public static let journaled = Self(rawValue: UInt32(MNT_JOURNALED))
        public static let noUserExtendedAttributes = Self(rawValue: UInt32(MNT_NOUSERXATTR))
        public static let deferredWrite = Self(rawValue: UInt32(MNT_DEFWRITE))
        public static let multiLabel = Self(rawValue: UInt32(MNT_MULTILABEL))
        public static let noAccessTime = Self(rawValue: UInt32(MNT_NOATIME))
        public static let strictAccessTime = Self(rawValue: UInt32(MNT_STRICTATIME))
        public static let snapshot = Self(rawValue: UInt32(MNT_SNAPSHOT))
    }

    public let fileSystemType: String
    public let mountPoint: FilePath
    public let device: String
    public let flags: MountFlags
    public let blockSize: UInt32
    public let totalBytes: UInt64
    public let availableBytes: UInt64

    public init(_ path: FilePath) throws(Errno) {
        var info = statfs()
        _ = try fileCall { unsafe path.withPlatformString { target in unsafe statfs(target, &info) } }
        try self.init(info)
    }

    public init(_ descriptor: FileDescriptor) throws(Errno) {
        var info = statfs()
        _ = try fileCall { unsafe fstatfs(descriptor.rawValue, &info) }
        try self.init(info)
    }

    private init(_ info: statfs) throws(Errno) {
        func fixedString<T>(_ tuple: T) -> String { withUnsafeBytes(of: tuple) { bytes in unsafe String(decoding: bytes.prefix { byte in byte != 0 }, as: UTF8.self) } }
        let size = UInt64(info.f_bsize)
        let total = info.f_blocks.multipliedReportingOverflow(by: size)
        let available = info.f_bavail.multipliedReportingOverflow(by: size)
        fileSystemType = fixedString(info.f_fstypename)
        mountPoint = withUnsafeBytes(of: info.f_mntonname) { bytes in
            unsafe bytes.baseAddress.map { pointer in unsafe FilePath(platformString: pointer.assumingMemoryBound(to: CChar.self)) } ?? FilePath()
        }
        device = fixedString(info.f_mntfromname)
        flags = MountFlags(rawValue: info.f_flags)
        blockSize = info.f_bsize
        switch (total.overflow ? nil : total.partialValue, available.overflow ? nil : available.partialValue) {
        case (let totalBytes?, let availableBytes?):
            self.totalBytes = totalBytes
            self.availableBytes = availableBytes
        default: throw .overflow
        }
    }

    public var isReadOnly: Bool { flags.contains(.readOnly) }
    public var isLocal: Bool { flags.contains(.local) }
}
