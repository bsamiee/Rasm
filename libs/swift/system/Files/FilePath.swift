internal import Darwin
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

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

    func url(isDirectory: Bool) -> URL { unsafe withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: isDirectory, relativeTo: nil) } }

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

    package func setPermissions(_ permissions: FilePermissions, relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) {
        _ = try fileCall { unsafe withPlatformString { path in unsafe fchmodat(directory.rawValue, path, permissions.rawValue, AT_SYMLINK_NOFOLLOW) } }
    }

    func makeDirectory(permissions: FilePermissions) throws(Errno) { _ = try fileCall { unsafe withPlatformString { path in unsafe mkdir(path, permissions.rawValue) } } }

    func status(followingLinks: Bool = true, relativeTo directory: FileDescriptor = .workingDirectory) throws(Errno) -> Stat? {
        do throws(Errno) { return try stat(relativeTo: directory, flags: followingLinks ? [] : .symlinkNoFollow) } catch .noSuchFileOrDirectory { return nil }
    }

    // --- [LINKS]

    func resolved() throws(Errno) -> FilePath {
        switch unsafe withPlatformString({ path in unsafe realpath(path, nil) }) {
        case nil: throw Errno(rawValue: errno)
        case let resolved?:
            defer { unsafe free(resolved) }
            return unsafe FilePath(platformString: resolved)
        }
    }

    func followingLinks(creatingParents: Bool = false, crossing: (FilePath) -> Void = { _ in }) throws(Errno) -> (path: FilePath, links: [FilePath]) {
        var directory: FilePath = try isAbsolute ? "/" : FilePath(".").resolved()
        var pending = Array(components.reversed())
        var links: [FilePath] = []
        while let component = pending.popLast() {
            let candidate = directory.appending(component)
            switch component.kind {
            case .currentDirectory, .parentDirectory:
                _ = try candidate.stat()
                directory = component.kind == .parentDirectory ? directory.removingLastComponent() : directory
            case .regular:
                do throws(Errno) {
                    let target = try candidate.linkTarget(requiringFile: creatingParents && pending.isEmpty)
                    crossing(candidate)
                    try Errno.require(links.count < Int(MAXSYMLINKS), .tooManySymbolicLinkLevels)
                    links.append(candidate)
                    directory = target.isAbsolute ? "/" : directory
                    pending.append(contentsOf: target.components.reversed())
                } catch .invalidArgument { directory = candidate } catch .noSuchFileOrDirectory where creatingParents && !pending.isEmpty {
                    do throws(Errno) {
                        try candidate.makeDirectory(permissions: [.ownerReadWriteExecute, .groupReadWriteExecute, .otherReadWriteExecute])
                        directory = candidate
                    } catch .fileExists { pending.append(component) }
                } catch .noSuchFileOrDirectory { return (candidate.appending(pending.reversed()), links) }
            }
        }
        return (directory, links)
    }

    private func linkTarget(requiringFile: Bool) throws(Errno) -> FilePath {
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { buffer throws(Errno) in
            let bytes = try unsafe Errno.require(buffer.baseAddress, or: .noMemory)
            let count = try fileCall(retryingInterrupts: true) { unsafe withPlatformString { path in unsafe readlink(path, bytes, buffer.count) } }
            try Errno.require(count < buffer.count, .fileNameTooLong)
            unsafe bytes[count] = 0
            let target = unsafe FilePath(platformString: bytes)
            try unsafe Errno.require(!requiringFile || (target.lastComponent?.kind == .regular && bytes[count - 1] != CChar(UInt8(ascii: "/"))), .isDirectory)
            return target
        }
    }

    // --- [TRAVERSAL]

    func forEachEntry(descending: Bool = true, _ visit: (FilePath, Stat) throws(FileError) -> Void) throws(FileError) {
        var name = unsafe withPlatformString { path in unsafe Array(UnsafeBufferPointer(start: path, count: length + 1)) }
        let (opened, code) = name.withUnsafeMutableBufferPointer { name in
            unsafe [name.baseAddress, nil].withUnsafeBufferPointer { roots in
                let tree = unsafe fts_open(roots.baseAddress, FTS_PHYSICAL | FTS_NOCHDIR, nil)
                return unsafe (tree, errno)
            }
        }
        let tree = try unsafe FileError.require(opened, or: .system(Errno(rawValue: code), at: self))
        try FileError.withCleanup { () throws(FileError) in
            while let entry = try unsafe nextEntry(in: tree, descending: descending) { try visit(entry.path, entry.status) }
        } cleanup: { () throws(FileError) in
            try FileError.catching(at: self) { _ = try fileCall { unsafe fts_close(tree) } }
        }
    }

    private func nextEntry(in tree: UnsafeMutablePointer<FTS>, descending: Bool) throws(FileError) -> (path: FilePath, status: Stat)? {
        errno = 0
        let entry = unsafe fts_read(tree)
        let code = errno
        switch unsafe entry?.pointee {
        case nil:
            try FileError.require(code == 0, .system(Errno(rawValue: code), at: self))
            return nil
        case let record?:
            let name = try unsafe FileError.require(record.fts_path, or: .system(.ioError, at: self))
            let path = unsafe FilePath(platformString: name)
            switch unsafe Int32(record.fts_info) {
            case FTS_DP: return try unsafe nextEntry(in: tree, descending: descending)
            case FTS_DNR, FTS_ERR, FTS_NS: throw .system(unsafe record.fts_errno == 0 ? .ioError : Errno(rawValue: record.fts_errno), at: path)
            case FTS_DC: throw .system(.tooManySymbolicLinkLevels, at: path)
            case FTS_D, FTS_DEFAULT, FTS_F, FTS_SL, FTS_SLNONE:
                let status = try unsafe FileError.require(record.fts_statp, or: .system(.ioError, at: path))
                try unsafe FileError.require(descending || Int32(record.fts_info) != FTS_D || fts_set(tree, entry, FTS_SKIP) == 0, .system(.ioError, at: path))
                return (path, unsafe Stat(rawValue: status.pointee))
            default: throw .system(.ioError, at: path)
            }
        }
    }
}
