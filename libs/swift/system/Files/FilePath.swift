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
        var name = [CChar](repeating: 0, count: capacity)
        _ = try fileCall { fill(&name, capacity) }
        self.init(platformString: name)
    }

    public var url: URL { url(isDirectory: false) }

    var ancestors: some Sequence<FilePath> {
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

    func followingLinks(creatingParents: Bool = false) throws(Errno) -> (path: FilePath, links: [FilePath]) {
        func follow(_ path: FilePath, from directory: FilePath, crossing links: [FilePath]) throws(Errno) -> (path: FilePath, links: [FilePath]) {
            switch path.components.first {
            case nil: return (directory, links)
            case let component?:
                let candidate = directory.appending(component)
                let remaining = FilePath(root: nil, path.components.dropFirst())
                switch component.kind {
                case .currentDirectory, .parentDirectory:
                    _ = try candidate.stat()
                    return try follow(remaining, from: component.kind == .parentDirectory ? directory.removingLastComponent() : directory, crossing: links)
                case .regular:
                    switch Result(catching: candidate.linkTarget) {
                    case .success(let target):
                        try Errno.require(links.count < Int(MAXSYMLINKS), .tooManySymbolicLinkLevels)
                        return try follow(target.appending(remaining.components), from: target.isAbsolute ? "/" : directory, crossing: links + [candidate])
                    case .failure(.invalidArgument): return try follow(remaining, from: candidate, crossing: links)
                    case .failure(.noSuchFileOrDirectory) where creatingParents && !remaining.isEmpty:
                        let refusal = Errno.failure { () throws(Errno) in try candidate.makeDirectory(permissions: [.ownerReadWriteExecute, .groupReadWriteExecute, .otherReadWriteExecute]) }
                        try refusal.flatMap { refusal in refusal == .fileExists ? nil : refusal }?.raise()
                        return try follow(path, from: directory, crossing: links)
                    case .failure(.noSuchFileOrDirectory): return (candidate.appending(remaining.components), links)
                    case .failure(let error): throw error
                    }
                }
            }
        }
        return try follow(self, from: isAbsolute ? "/" : FilePath(".").resolved(), crossing: [])
    }

    private func linkTarget() throws(Errno) -> FilePath {
        try FilePath(capacity: Int(MAXPATHLEN) + 1) { buffer, capacity in unsafe withPlatformString { path in Int32(unsafe readlink(path, &buffer, capacity - 1)) } }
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
        defer { unsafe fts_close(tree) }
        while let entry = try unsafe nextEntry(in: tree, descending: descending) { try visit(entry.path, entry.status) }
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
            let path = unsafe FilePath(platformString: record.fts_path)
            switch unsafe Int32(record.fts_info) {
            case FTS_DP: return try unsafe nextEntry(in: tree, descending: descending)
            case FTS_DNR, FTS_ERR, FTS_NS: throw .system(Errno(rawValue: unsafe record.fts_errno), at: path)
            case FTS_DC: throw .system(.tooManySymbolicLinkLevels, at: path)
            default:
                _ = unsafe fts_set(tree, entry, descending ? 0 : FTS_SKIP)
                return (path, unsafe Stat(rawValue: record.fts_statp.pointee))
            }
        }
    }
}
