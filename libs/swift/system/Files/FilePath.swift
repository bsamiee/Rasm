internal import Concurrency
internal import Darwin
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

private final class CopyProgress {
    private let manager: ProgressManager
    private let elapsed: () -> Duration
    private var finished: UInt64 = 0

    init(_ manager: ProgressManager, sizes: [UInt64], elapsed: @escaping () -> Duration) {
        self.manager = manager
        self.elapsed = elapsed
        manager.totalByteCount = sizes.reduce(0) { total, size in total + size }
        manager.totalFileCount = sizes.count
        let units = max(Int(clamping: manager.totalByteCount), 1)
        manager.setCounts { _, total in total = units }
    }

    func advance(_ copied: UInt64) { reach(finished + copied) }

    func finishFile(_ copied: UInt64) {
        finished = min(finished + copied, manager.totalByteCount)
        manager.completedFileCount = min(manager.completedFileCount + 1, manager.totalFileCount)
        reach(finished)
    }

    func finish() {
        manager.completedFileCount = manager.totalFileCount
        reach(manager.totalByteCount)
        manager.setCounts { completed, total in completed = total ?? completed }
    }

    private func reach(_ bytes: UInt64) {
        let reached = min(bytes, manager.totalByteCount)
        let rate = Double(reached) / max(elapsed() / .seconds(1), .leastNormalMagnitude)
        manager.completedByteCount = reached
        manager.setCounts { completed, _ in completed = Int(clamping: reached) }
        manager.throughput = UInt64(exactly: rate.rounded(.towardZero)) ?? manager.throughput
        manager.estimatedTimeRemaining = rate > 0 ? .seconds(Double(manager.totalByteCount - reached) / rate) : manager.estimatedTimeRemaining
    }
}

@MemberwiseInit(.fileprivate) private final class Copying {
    fileprivate let source: FilePath
    fileprivate let destination: FilePath
    fileprivate let options: FilePath.CopyOptions
    fileprivate let ignoresAttribute: (String) -> Bool
    fileprivate let progress: CopyProgress?
    @Init(.ignore) var failure: FileError? = nil

    func run() throws(FileError) {
        let state = unsafe copyfile_state_alloc()
        defer { _ = unsafe copyfile_state_free(state) }
        let callback: copyfile_callback_t = { what, stage, state, from, to, context in
            let code = Errno(rawValue: errno)
            let copying = unsafe context.map { address in unsafe Unmanaged<Copying>.fromOpaque(address).takeUnretainedValue() }
            return unsafe copying?.receive(what, stage: stage, state: state, from: from, to: to, code: code) ?? COPYFILE_QUIT
        }
        try FileError.catching(at: source) {
            _ = try fileCall { unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) }
            _ = try fileCall { unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque()) }
        }
        do throws(Errno) { _ = try fileCall { unsafe source.withPlatformString { from in unsafe destination.withPlatformString { to in unsafe copyfile(from, to, state, options.rawValue) } } } } catch
        { throw failure ?? FileError.copyFailed(from: source, to: destination, cause: error) }
        progress?.finish()
    }

    private func receive(_ what: Int32, stage: Int32, state: copyfile_state_t?, from: UnsafePointer<CChar>?, to: UnsafePointer<CChar>?, code: Errno) -> Int32 {
        var copied: off_t = 0
        _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
        var name: UnsafePointer<CChar>?
        _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &name)
        let isIgnored = what == COPYFILE_COPY_XATTR && (unsafe name.map { name in ignoresAttribute(unsafe String(cString: name)) }) == true
        switch (what, stage) {
        case (_, _) where Task.isCancelled:
            failure = failure ?? FileError.cancelled
            return COPYFILE_QUIT
        case (COPYFILE_COPY_XATTR, COPYFILE_START) where isIgnored: return COPYFILE_SKIP
        case (COPYFILE_COPY_XATTR, COPYFILE_ERR) where isIgnored && !options.contains(.unpack): return COPYFILE_CONTINUE
        case (_, COPYFILE_ERR):
            let (from, to) = unsafe (from.map(FilePath.init(platformString:)) ?? source, to.map(FilePath.init(platformString:)) ?? destination)
            failure = failure ?? FileError.copyFailed(from: from, to: to, cause: code)
            return COPYFILE_QUIT
        case (COPYFILE_COPY_DATA, COPYFILE_PROGRESS): progress?.advance(UInt64(clamping: copied))
        case (COPYFILE_RECURSE_FILE, COPYFILE_FINISH): progress?.finishFile(UInt64(clamping: copied))
        default: ()
        }
        return COPYFILE_CONTINUE
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilePath {
    @MemberwiseInit(.public) public struct CopyOptions: OptionSet, Hashable, Sendable {
        public let rawValue: copyfile_flags_t

        public static let acl = Self(rawValue: copyfile_flags_t(COPYFILE_ACL))
        public static let stat = Self(rawValue: copyfile_flags_t(COPYFILE_STAT))
        public static let extendedAttributes = Self(rawValue: copyfile_flags_t(COPYFILE_XATTR))
        public static let data = Self(rawValue: copyfile_flags_t(COPYFILE_DATA))
        public static let security = Self(rawValue: copyfile_flags_t(COPYFILE_SECURITY))
        public static let metadata = Self(rawValue: copyfile_flags_t(COPYFILE_METADATA))
        public static let all = Self(rawValue: copyfile_flags_t(COPYFILE_ALL))
        public static let recursive = Self(rawValue: copyfile_flags_t(COPYFILE_RECURSIVE))
        public static let exclusive = Self(rawValue: copyfile_flags_t(COPYFILE_EXCL))
        public static let noFollowSource = Self(rawValue: copyfile_flags_t(COPYFILE_NOFOLLOW_SRC))
        public static let noFollowDestination = Self(rawValue: copyfile_flags_t(COPYFILE_NOFOLLOW_DST))
        public static let noFollow = Self(rawValue: copyfile_flags_t(COPYFILE_NOFOLLOW))
        public static let move = Self(rawValue: copyfile_flags_t(COPYFILE_MOVE))
        public static let unlink = Self(rawValue: copyfile_flags_t(COPYFILE_UNLINK))
        public static let pack = Self(rawValue: copyfile_flags_t(COPYFILE_PACK))
        public static let unpack = Self(rawValue: copyfile_flags_t(COPYFILE_UNPACK))
        public static let clone = Self(rawValue: copyfile_flags_t(COPYFILE_CLONE))
        public static let cloneForce = Self(rawValue: copyfile_flags_t(COPYFILE_CLONE_FORCE))
        public static let runInPlace = Self(rawValue: copyfile_flags_t(COPYFILE_RUN_IN_PLACE))
        public static let dataSparse = Self(rawValue: copyfile_flags_t(COPYFILE_DATA_SPARSE))
        public static let preserveDestinationTracked = Self(rawValue: copyfile_flags_t(COPYFILE_PRESERVE_DST_TRACKED))
        public static let verbose = Self(rawValue: copyfile_flags_t(COPYFILE_VERBOSE))
    }

    @MemberwiseInit(.public) public struct RenameOptions: OptionSet, Hashable, Sendable {
        public let rawValue: UInt32

        public static let seclude = Self(rawValue: UInt32(RENAME_SECLUDE))
        public static let swap = Self(rawValue: UInt32(RENAME_SWAP))
        public static let exclusive = Self(rawValue: UInt32(RENAME_EXCL))
        public static let noFollowAny = Self(rawValue: UInt32(RENAME_NOFOLLOW_ANY))
        public static let resolveBeneath = Self(rawValue: UInt32(RENAME_RESOLVE_BENEATH))
    }

    package init(capacity: Int = Int(MAXPATHLEN), filling fill: (inout [CChar], Int) -> Int32) throws(Errno) {
        var name = [CChar](repeating: 0, count: capacity)
        _ = try fileCall { fill(&name, capacity) }
        self.init(platformString: name)
    }

    public init(inode: Inode, fileSystemOf path: FilePath) throws(Errno) {
        var fileSystem = statfs()
        _ = try fileCall { unsafe path.withPlatformString { path in unsafe statfs(path, &fileSystem) } }
        try self.init { name, capacity in Int32(clamping: unsafe fsgetpath(&name, capacity, &fileSystem.f_fsid, inode.rawValue)) }
    }

    public var url: URL { unsafe withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil) } }

    public func setFlags(_ flags: FileFlags) throws(Errno) { _ = try fileCall { unsafe withPlatformString { path in unsafe chflags(path, flags.rawValue) } } }

    public func unlink() throws(Errno) { _ = try fileCall { unsafe withPlatformString { path in unsafe Darwin.unlink(path) } } }

    public func removeDirectory() throws(Errno) { _ = try fileCall { unsafe withPlatformString { path in unsafe rmdir(path) } } }

    public func rename(
        to destination: FilePath, relativeTo directory: FileDescriptor = .workingDirectory, destinationRelativeTo destinationDirectory: FileDescriptor? = nil, options: RenameOptions = []
    ) throws(Errno) {
        _ = try fileCall {
            unsafe withPlatformString { source in
                unsafe destination.withPlatformString { target in unsafe renameatx_np(directory.rawValue, source, (destinationDirectory ?? directory).rawValue, target, options.rawValue) }
            }
        }
    }

    // --- [COPYING]

    @concurrent public func copy(
        to destination: FilePath, options: CopyOptions, ignoringExtendedAttributes filter: (@Sendable (String) -> Bool)? = nil, subprogress: consuming Subprogress? = nil,
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(FileError) {
        let ignores: @Sendable (String) -> Bool =
            switch filter {
            case nil: { _ in false }
            case let filter? where options.isDisjoint(with: [.clone, .cloneForce]): filter
            case .some: throw .system(.invalidArgument, at: self)
            }
        let manager = subprogress.take()?.start(totalCount: nil)
        let start = clock.now
        try await withTaskExecutorPreference(Self.copyQueue) { () async throws(FileError) in
            try FileError.checkCancellation()
            let progress = try manager.map { manager throws(FileError) in CopyProgress(manager, sizes: try copiedSizes(options)) { start.duration(to: clock.now) } }
            try Copying(source: self, destination: destination, options: options, ignoresAttribute: ignores, progress: progress).run()
        }
    }

    private static let copyQueue = DispatchQueue(label: "Files.copy", attributes: .concurrent)

    private func copiedSizes(_ options: CopyOptions) throws(FileError) -> [UInt64] {
        let followsLinks = options.isDisjoint(with: [.noFollowSource, .clone, .cloneForce])
        let copiesData = options.isDisjoint(with: [.pack, .unpack]) && !options.isDisjoint(with: [.data, .dataSparse, .clone, .cloneForce])
        return try FileError.catching(at: self) {
            let isTree = try options.contains(.recursive) && stat(followTargetSymlink: followsLinks).type == .directory
            let entries = try isTree ? FileManager.default.subpathsOfDirectory(atPath: string).map { entry in appending(entry) } : [self]
            return try entries.compactMap { entry in
                try Task.checkCancellation()
                let named = try entry.stat(followTargetSymlink: false)
                let read = try named.type == .symbolicLink && followsLinks ? entry.stat() : named
                return named.type == .directory ? nil : copiesData && read.type == .regular ? UInt64(clamping: read.size) : 0
            }
        }
    }
}
