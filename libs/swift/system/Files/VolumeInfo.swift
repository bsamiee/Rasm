internal import Darwin
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct VolumeInfo: Equatable, Sendable {
    package let fileSystemType: String
    package let mountPoint: FilePath
    package let device: String
    package let flags: UInt32
    package let blockSize: UInt32
    package let totalBytes: UInt64
    package let availableBytes: UInt64

    package var isReadOnly: Bool { flags & UInt32(MNT_RDONLY) != 0 }
    package var isLocal: Bool { flags & UInt32(MNT_LOCAL) != 0 }

    package init(at path: FilePath) throws(Errno) {
        var info = statfs()
        let status: Int32 = unsafe path.withPlatformString { target in unsafe statfs(target, &info) }
        guard status == 0 else { throw Errno(rawValue: errno) }
        func fixedString<T>(_ tuple: T) -> String {
            withUnsafeBytes(of: tuple) { bytes in unsafe String(decoding: bytes.prefix { byte in byte != 0 }, as: UTF8.self) }
        }
        let size = UInt64(info.f_bsize)
        fileSystemType = fixedString(info.f_fstypename)
        mountPoint = FilePath(fixedString(info.f_mntonname))
        device = fixedString(info.f_mntfromname)
        flags = info.f_flags
        blockSize = info.f_bsize
        totalBytes = info.f_blocks * size
        availableBytes = info.f_bavail * size
    }
}
