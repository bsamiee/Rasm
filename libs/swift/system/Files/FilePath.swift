internal import Darwin
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

extension Stat {
    public struct Identity: Hashable, Sendable {
        public let device: DeviceID
        public let inode: Inode
    }

    public struct Revision: Hashable, Sendable {
        public let identity: Identity
        public let size: Int64
        public let modified: Duration
    }

    public var identity: Identity { Identity(device: deviceID, inode: inode) }
    public var modified: Duration { Duration(st_mtim) }
    public var modificationDate: Date { Date(timeIntervalSince1970: TimeInterval(st_mtim.tv_sec)) + Duration.nanoseconds(st_mtim.tv_nsec) / .seconds(1) }

    public var revision: Revision { Revision(identity: identity, size: size, modified: modified) }

    package var contentVersion: Stat {
        var version = self
        version.st_atim = st_mtim
        return version
    }
}

extension Date {
    var unixDuration: Duration {
        get throws(Errno) {
            _ = try Errno.require(Int64(exactly: timeIntervalSince1970.rounded(.towardZero)), or: .overflow)
            return .seconds(timeIntervalSince1970)
        }
    }
}

extension FilePath {
    @MemberwiseInit(.public) public struct RenameOptions: OptionSet, Hashable, Sendable {
        public static let exclusive = Self(rawValue: UInt32(RENAME_EXCL))
        public static let noFollowAny = Self(rawValue: UInt32(RENAME_NOFOLLOW_ANY))
        public static let resolveBeneath = Self(rawValue: UInt32(RENAME_RESOLVE_BENEATH))
        public static let seclude = Self(rawValue: UInt32(RENAME_SECLUDE))
        public static let swap = Self(rawValue: UInt32(RENAME_SWAP))

        public let rawValue: UInt32
    }

    public init(inode: Inode, fileSystemOf path: FilePath) throws(Errno) {
        var fileSystem = statfs()
        _ = try fileCall { unsafe path.withPlatformString { path in unsafe statfs(path, &fileSystem) } }
        try self.init { name, capacity in Int32(clamping: unsafe fsgetpath(&name, capacity, &fileSystem.f_fsid, inode.rawValue)) }
    }

    package init(capacity: Int = Int(MAXPATHLEN), filling fill: (inout [CChar], Int) -> Int32) throws(Errno) {
        try Errno.require(capacity > 0, .invalidArgument)
        var name = [CChar](repeating: 0, count: capacity)
        _ = try fileCall { fill(&name, capacity) }
        try Errno.require(name.contains(0), .fileNameTooLong)
        self.init(platformString: name)
    }

    public var url: URL { url(isDirectory: false) }

    package var ancestors: some Sequence<FilePath> {
        sequence(first: self) { path in
            let parent = path.removingLastComponent()
            return parent == path ? nil : parent
        }
    }

    public func url(isDirectory: Bool) -> URL { unsafe withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: isDirectory, relativeTo: nil) } }

    // --- [ENTRIES]

    public func removeDirectory() throws(Errno) { _ = try fileCall { unsafe withPlatformString { path in unsafe rmdir(path) } } }
    public func setFlags(_ flags: FileFlags) throws(Errno) { _ = try fileCall { unsafe withPlatformString { path in unsafe chflags(path, flags.rawValue) } } }

    public func rename(
        to destination: FilePath, relativeTo directory: FileDescriptor = .workingDirectory, destinationRelativeTo destinationDirectory: FileDescriptor? = nil, options: RenameOptions = []
    ) throws(Errno) {
        _ = try fileCall {
            unsafe withPlatformString { source in
                unsafe destination.withPlatformString { target in unsafe renameatx_np(directory.rawValue, source, (destinationDirectory ?? directory).rawValue, target, options.rawValue) }
            }
        }
    }

    public func unlink(relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) {
        _ = try fileCall { unsafe withPlatformString { path in unsafe unlinkat(directory.rawValue, path, 0) } }
    }

    public func setPermissions(_ permissions: FilePermissions, relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) {
        _ = try fileCall { unsafe withPlatformString { path in unsafe fchmodat(directory.rawValue, path, permissions.rawValue, AT_SYMLINK_NOFOLLOW) } }
    }

    public func makeDirectory(permissions: FilePermissions, relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) {
        _ = try fileCall { unsafe withPlatformString { path in unsafe mkdirat(directory.rawValue, path, permissions.rawValue) } }
    }

    public func status(followingLinks: Bool = true, relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) -> Stat? {
        do throws(Errno) { return try stat(relativeTo: directory, flags: followingLinks ? [] : .symlinkNoFollow) } catch .noSuchFileOrDirectory { return nil }
    }

    // --- [LINKS]

    public func createSymbolicLink(pointingTo target: FilePath, relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) {
        _ = try fileCall { unsafe withPlatformString { path in unsafe target.withPlatformString { target in unsafe symlinkat(target, directory.rawValue, path) } } }
    }

    public func symbolicLinkTarget(relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) -> FilePath { FilePath(platformString: try linkBytes(relativeTo: directory)) }

    public func resolved() throws(Errno) -> FilePath {
        switch unsafe withPlatformString({ path in unsafe realpath(path, nil) }) {
        case nil: throw Errno(rawValue: errno)
        case let resolved?:
            defer { unsafe free(resolved) }
            return unsafe FilePath(platformString: resolved)
        }
    }

    func followingLinks(creatingParents: Bool = false, followingLast: Bool = true, allowingPartial: Bool = false, crossing: (FilePath) -> Void = { _ in }) throws(Errno) -> FilePath {
        var directory = try isAbsolute ? FilePath(root: root) : FilePath(".").resolved()
        var pending = Array(components.reversed())
        var remaining = MAXSYMLINKS
        while let component = pending.popLast() {
            let candidate = directory.appending(component)
            switch component.kind {
            case .currentDirectory, .parentDirectory:
                do throws(Errno) { _ = try candidate.stat() } catch where allowingPartial { return candidate.appending(pending.reversed()) }
                directory = component.kind == .parentDirectory ? directory.removingLastComponent() : directory
            case .regular where !followingLast && pending.isEmpty: return candidate
            case .regular:
                do throws(Errno) {
                    let bytes = try candidate.linkBytes()
                    let target = FilePath(platformString: bytes)
                    let needsName = creatingParents && pending.isEmpty
                    try Errno.require(!needsName || (target.lastComponent?.kind == .regular && bytes.dropLast().last != CChar(UInt8(ascii: "/"))), .isDirectory)
                    crossing(candidate)
                    try Errno.require(remaining > 0, .tooManySymbolicLinkLevels)
                    remaining -= 1
                    directory = target.isAbsolute ? FilePath(root: target.root) : directory
                    pending.append(contentsOf: target.components.reversed())
                } catch .invalidArgument { directory = candidate } catch .noSuchFileOrDirectory where creatingParents && !pending.isEmpty {
                    do throws(Errno) {
                        try candidate.makeDirectory(permissions: [.ownerReadWriteExecute, .groupReadWriteExecute, .otherReadWriteExecute])
                        directory = candidate
                    } catch .fileExists { pending.append(component) }
                } catch where allowingPartial || error == .noSuchFileOrDirectory { return candidate.appending(pending.reversed()) }
            }
        }
        return directory
    }

    func linkBytes(relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) -> [CChar] {
        try unsafe Self.linkBytes { bytes, capacity in unsafe withPlatformString { path in unsafe readlinkat(directory.rawValue, path, bytes, capacity) } }
    }

    static func linkBytes(_ read: (UnsafeMutablePointer<CChar>, Int) -> Int) throws(Errno) -> [CChar] {
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer throws(Errno) in
            let bytes = try unsafe Errno.require(buffer.baseAddress, or: .noMemory)
            let count = try fileCall(retryingInterrupts: true) { unsafe read(bytes, buffer.count) }
            try Errno.require(count < buffer.count, .fileNameTooLong)
            unsafe bytes[count] = 0
            return unsafe Array(UnsafeBufferPointer(start: bytes, count: count + 1))
        }
    }

    // --- [TRAVERSAL]

    func forEachEntry(descending: Bool = true, followingRoot: Bool = false, _ visit: (FilePath, Stat) throws(FileError) -> Void) throws(FileError) {
        let options: Int32 = FTS_PHYSICAL | FTS_NOCHDIR | (followingRoot ? FTS_COMFOLLOW : 0)
        var name = unsafe withPlatformString { path in unsafe Array(UnsafeBufferPointer(start: path, count: length + 1)) }
        let (opened, code) = name.withUnsafeMutableBufferPointer { name in
            unsafe [name.baseAddress, nil].withUnsafeBufferPointer { roots in
                let tree = unsafe fts_open(roots.baseAddress, options, nil)
                return unsafe (tree, errno)
            }
        }
        let tree = try unsafe FileError.require(opened, or: .system(Errno(rawValue: code), at: self))
        func next() throws(FileError) -> UnsafeMutablePointer<FTSENT>? {
            errno = 0
            let (entry, code) = unsafe (fts_read(tree), errno)
            try unsafe FileError.require(entry != nil || code == 0, .system(Errno(rawValue: code), at: self))
            return unsafe entry
        }
        try FileError.withCleanup { () throws(FileError) in
            while let entry = try unsafe next() {
                let record = unsafe entry.pointee
                let name = try unsafe FileError.require(record.fts_path, or: .system(.ioError, at: self))
                let path = unsafe FilePath(platformString: name)
                switch unsafe Int32(record.fts_info) {
                case FTS_DP: continue
                case FTS_DNR, FTS_ERR, FTS_NS: throw .system(unsafe record.fts_errno == 0 ? .ioError : Errno(rawValue: record.fts_errno), at: path)
                case FTS_DC: throw .system(.tooManySymbolicLinkLevels, at: path)
                case FTS_D, FTS_DEFAULT, FTS_F, FTS_SL, FTS_SLNONE:
                    let status = try unsafe FileError.require(record.fts_statp, or: .system(.ioError, at: path))
                    try unsafe FileError.require(descending || Int32(record.fts_info) != FTS_D || fts_set(tree, entry, FTS_SKIP) == 0, .system(.ioError, at: path))
                    try unsafe visit(path, Stat(rawValue: status.pointee))
                default: throw .system(.ioError, at: path)
                }
            }
        } cleanup: { () throws(FileError) in
            try FileError.catching(at: self) { _ = try fileCall { unsafe fts_close(tree) } }
        }
    }
}
