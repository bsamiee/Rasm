internal import CasePathsCore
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

    init(_ manager: ProgressManager, bytes: UInt64, files: Int, elapsed: @escaping () -> Duration) {
        self.manager = manager
        self.elapsed = elapsed
        (manager.totalByteCount, manager.totalFileCount) = (bytes, files)
        manager.setCounts { _, total in total = Int(clamping: bytes) + files }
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
    }

    private func reach(_ bytes: UInt64) {
        let reached = min(bytes, manager.totalByteCount)
        let units = Int(clamping: reached) + manager.completedFileCount
        let rate = Double(reached) / max(elapsed() / .seconds(1), .leastNormalMagnitude)
        manager.completedByteCount = reached
        manager.setCounts { completed, _ in completed = units }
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

    func run(isTree: Bool) throws(FileError) {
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
        do throws(Errno) { _ = try fileCall { unsafe copyfile(source.string + (isTree ? "/" : ""), destination.string, state, options.rawValue) } } catch {
            throw failure ?? FileError.copyFailed(from: source, to: destination, cause: error)
        }
        progress?.finish()
    }

    private func receive(_ what: Int32, stage: Int32, state: copyfile_state_t?, from: UnsafePointer<CChar>?, to: UnsafePointer<CChar>?, code: Errno) -> Int32 {
        let entry = unsafe (from: from.map(FilePath.init(platformString:)) ?? source, to: to.map(FilePath.init(platformString:)) ?? destination)
        switch (what, stage) {
        case (_, _) where Task.isCancelled: return quit(at: entry, .canceled)
        case (COPYFILE_COPY_XATTR, COPYFILE_START) where unsafe ignoresAttribute(of: state): return COPYFILE_SKIP
        case (COPYFILE_COPY_XATTR, COPYFILE_ERR) where unsafe !options.contains(.unpack) && ignoresAttribute(of: state): return COPYFILE_CONTINUE
        case (_, COPYFILE_ERR): return quit(at: entry, code)
        case (COPYFILE_COPY_DATA, COPYFILE_PROGRESS): progress?.advance(unsafe copiedBytes(in: state))
        case (COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
            var isCloned = false
            _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_WAS_CLONED), &isCloned)
            let cloned = isCloned ? Result { () throws(Errno) in try entry.from.stat(followTargetSymlink: false).size }[case: \.success] : nil
            progress?.finishFile(unsafe cloned.map { size in UInt64(clamping: size) } ?? copiedBytes(in: state))
        default: ()
        }
        return COPYFILE_CONTINUE
    }

    private func quit(at entry: (from: FilePath, to: FilePath), _ code: Errno) -> Int32 {
        failure = failure ?? .copyFailed(from: entry.from, to: entry.to, cause: code)
        return COPYFILE_QUIT
    }

    private func copiedBytes(in state: copyfile_state_t?) -> UInt64 {
        var copied: off_t = 0
        _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
        return UInt64(clamping: copied)
    }

    private func ignoresAttribute(of state: copyfile_state_t?) -> Bool {
        var name: UnsafePointer<CChar>?
        _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &name)
        return unsafe name.map { name in ignoresAttribute(unsafe String(cString: name)) } ?? false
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

    public enum CopyIntent: CaseIterable, Sendable {
        case copy
        case save
        case share
        case sync
        case backup

        private var value: Int32 {
            switch self {
            case .copy: XATTR_OPERATION_INTENT_COPY
            case .save: XATTR_OPERATION_INTENT_SAVE
            case .share: XATTR_OPERATION_INTENT_SHARE
            case .sync: XATTR_OPERATION_INTENT_SYNC
            case .backup: XATTR_OPERATION_INTENT_BACKUP
            }
        }

        public func ignores(_ attribute: String) -> Bool { unsafe xattr_preserve_for_intent(attribute, xattr_operation_intent_t(value)) == 0 }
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

    public var url: URL { url(isDirectory: false) }

    func url(isDirectory: Bool) -> URL { unsafe withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: isDirectory, relativeTo: nil) } }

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

    // --- [LINKS]

    var ancestors: some Sequence<FilePath> {
        sequence(first: self) { path in
            let parent = path.removingLastComponent()
            return parent == path ? nil : parent
        }
    }

    func resolved() throws(Errno) -> FilePath {
        switch unsafe withPlatformString({ path in unsafe realpath(path, nil) }) {
        case nil: throw Errno(rawValue: errno)
        case let resolved?:
            defer { unsafe free(resolved) }
            return unsafe FilePath(platformString: resolved)
        }
    }

    func followingLinks() throws(Errno) -> FilePath {
        let links = sequence(first: self) { path in
            Result { try FileManager.default.destinationOfSymbolicLink(atPath: path.string) }[case: \.success].map { target in path.removingLastComponent().pushing(FilePath(target)) }
        }
        let followed = Array(links.prefix(Int(MAXSYMLINKS) + 1))
        return switch followed.last {
        case let last? where followed.count <= Int(MAXSYMLINKS): last
        default: throw .tooManySymbolicLinkLevels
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
            let isTree = try copiesTree(to: destination, options)
            let progress = try manager.map { manager throws(FileError) in
                let (bytes, files) = try copiedTotals(options, isTree: isTree)
                return CopyProgress(manager, bytes: bytes, files: files) { start.duration(to: clock.now) }
            }
            try Copying(source: self, destination: destination, options: options, ignoresAttribute: ignores, progress: progress).run(isTree: isTree)
        }
    }

    private static let copyQueue = DispatchQueue(label: "Files.copy", attributes: .concurrent)

    private func copiesTree(to destination: FilePath, _ options: CopyOptions) throws(FileError) -> Bool {
        switch options.contains(.recursive) {
        case false: return false
        case true:
            let source = try FileError.catching(at: self) { () throws(any Error) -> Stat in try stat(followTargetSymlink: options.followsLinks) }
            let occupant = try destination.url.status()
            let folders = destination.ancestors.lazy.map { path in Result { () throws(Errno) -> FilePath in try (path.isEmpty ? "." : path).resolved() } }
            let folder = folders.compactMap { folder in folder[case: \.success] }.first
            let isInside = try FileError.catching(at: self) { () throws(any Error) -> Bool? in try folder?.starts(with: resolved()) }
            switch (source.type, occupant?.type, isInside) {
            case (.directory, _, true?): throw .system(.invalidArgument, at: destination)
            case (.directory, _, _): return true
            case (_, .directory?, _): throw .system(.isDirectory, at: destination)
            case (_, _, _): return false
            }
        }
    }

    private func copiedTotals(_ options: CopyOptions, isTree: Bool) throws(FileError) -> (bytes: UInt64, files: Int) {
        var unreadable: (file: FilePath, error: any Error)?
        let refuse = { (file: URL, error: any Error) -> Bool in
            unreadable = (file.filePath, error)
            return false
        }
        let totals = try FileError.catching(at: self) { () throws(any Error) -> (bytes: UInt64, files: Int) in
            let keys = Array(CopyOptions.sizeKeys)
            let walk = isTree ? FileManager.default.enumerator(at: try resolved().url, includingPropertiesForKeys: keys, options: [], errorHandler: refuse) : nil
            let entries: AnySequence<URL> = walk.map { walk in AnySequence(walk.lazy.compactMap { entry in entry as? URL }) } ?? AnySequence([url])
            let sizes = entries.lazy.map { entry in Result { try options.copiedSize(of: entry) } }
            return try sizes.reduce(into: (bytes: 0, files: 0)) { (totals: inout (bytes: UInt64, files: Int), size: Result<UInt64?, any Error>) in
                try Task.checkCancellation()
                let size = try size.get()
                totals = (totals.bytes + (size ?? 0), totals.files + (size == nil ? 0 : 1))
            }
        }
        return try unreadable.map { unreadable throws(FileError) in try FileError.catching(at: unreadable.file) { throw unreadable.error } } ?? totals
    }
}

extension FilePath.CopyOptions {
    fileprivate static let sizeKeys: Set<URLResourceKey> = [.fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey]

    fileprivate var followsLinks: Bool { isDisjoint(with: [.noFollowSource, .clone, .cloneForce]) }

    private var copiesData: Bool { isDisjoint(with: [.pack, .unpack]) && !isDisjoint(with: [.data, .dataSparse, .clone, .cloneForce]) }

    fileprivate func copiedSize(of entry: URL) throws(any Error) -> UInt64? {
        let values = try entry.resourceValues(forKeys: Self.sizeKeys)
        let linked = try values.isSymbolicLink == true && followsLinks ? entry.status() : nil
        return switch (values.isDirectory, copiesData, values.isSymbolicLink) {
        case (true?, _, _): nil
        case (_, false, _): 0
        case (_, true, true?): linked?.type == .regular ? UInt64(clamping: linked?.size ?? 0) : 0
        case (_, true, _): UInt64(clamping: values.fileSize ?? 0)
        }
    }
}
