internal import Darwin
public import System

// --- [MODELS] --------------------------------------------------------------------------

public struct VolumeInfo: Equatable, Sendable {
    public let fileSystemType: String
    public let mountPoint: FilePath
    public let device: String
    public let flags: UInt32
    public let blockSize: UInt32
    public let totalBytes: UInt64
    public let availableBytes: UInt64

    public var isReadOnly: Bool { flags & UInt32(MNT_RDONLY) != 0 }
    public var isLocal: Bool { flags & UInt32(MNT_LOCAL) != 0 }

    public init(at path: FilePath) throws(Errno) {
        var info = statfs()
        _ = try fileCall { unsafe path.withPlatformString { target in unsafe statfs(target, &info) } }
        func fixedString<T>(_ tuple: T) -> String { withUnsafeBytes(of: tuple) { bytes in unsafe String(decoding: bytes.prefix { byte in byte != 0 }, as: UTF8.self) } }
        let size = UInt64(info.f_bsize)
        let total = info.f_blocks.multipliedReportingOverflow(by: size)
        let available = info.f_bavail.multipliedReportingOverflow(by: size)
        fileSystemType = fixedString(info.f_fstypename)
        mountPoint = withUnsafeBytes(of: info.f_mntonname) { bytes in
            unsafe bytes.baseAddress.map { pointer in unsafe FilePath(platformString: pointer.assumingMemoryBound(to: CChar.self)) } ?? FilePath()
        }
        device = fixedString(info.f_mntfromname)
        flags = info.f_flags
        blockSize = info.f_bsize
        switch (total.overflow, available.overflow) {
        case (false, false):
            totalBytes = total.partialValue
            availableBytes = available.partialValue
        default: throw .overflow
        }
    }
}
