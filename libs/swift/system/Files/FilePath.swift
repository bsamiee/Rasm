internal import Darwin
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

private final class Copying: Sendable {
    private struct Totals {
        let bytes: UInt64
        let files: Int

        func including(size: Int64) throws(Errno) -> Self {
            let addedBytes = bytes.addingReportingOverflow(UInt64(clamping: size))
            let addedFile = files.addingReportingOverflow(1)
            return switch addedBytes.overflow || addedFile.overflow ? -1 : size {
            case ..<0: throw .overflow
            default: Self(bytes: addedBytes.partialValue, files: addedFile.partialValue)
            }
        }
    }

    static let queue = DispatchQueue(label: String(reflecting: Copying.self), attributes: .concurrent)

    let source: FilePath
    let destination: FilePath
    let options: FilePath.CopyOptions
    let ignoreExtendedAttribute: (@Sendable (String) -> Bool)?
    let progress: ProgressManager?
    let elapsed: @Sendable () -> Duration
    let cancelled = Atomic<Bool>(false)
    let finished = Atomic<UInt64>(0)
    let failure = Mutex<FileError?>(nil)

    init(
        _ source: FilePath, to destination: FilePath, options: FilePath.CopyOptions, ignoreExtendedAttribute: (@Sendable (String) -> Bool)?, progress: ProgressManager?,
        elapsed: @escaping @Sendable () -> Duration
    ) {
        self.source = source
        self.destination = destination
        self.options = options
        self.ignoreExtendedAttribute = ignoreExtendedAttribute
        self.progress = progress
        self.elapsed = elapsed
    }

    private func checkCancellation() throws(FileError) {
        let result: Result<Void, FileError> = cancelled.load(ordering: .relaxed) ? .failure(.init(.cancelled)) : .success(())
        try result.get()
    }

    // --- [MEASUREMENT]

    private var followsSourceLinks: Bool { options.isDisjoint(with: [.noFollowSource, .clone, .cloneForce]) }

    private var measuresData: Bool { options.isDisjoint(with: [.pack, .unpack]) && !options.isDisjoint(with: [.data, .dataSparse, .clone, .cloneForce]) }

    private var totals: Totals {
        get throws(FileError) {
            let root = try statSource()
            return switch root.type {
            case .directory where options.contains(.recursive): try treeTotals()
            case .directory: Totals(bytes: 0, files: 0)
            default: try FileError.catching(as: FileError.system(source)) { () throws(Errno) in try Totals(bytes: 0, files: 0).including(size: measuresData && root.type == .regular ? root.size : 0) }
            }
        }
    }

    private func statSource() throws(FileError) -> Stat { try FileError.catching(as: FileError.system(source)) { () throws(Errno) in try source.stat(followTargetSymlink: followsSourceLinks) } }

    private func treeTotals() throws(FileError) -> Totals {
        let flags = FTS_NOCHDIR | FTS_PHYSICAL | (followsSourceLinks ? FTS_COMFOLLOW : 0)
        let (opened, openError) = unsafe source.withPlatformString { path in
            let opened = unsafe fts_open([UnsafeMutablePointer(mutating: path), nil], flags, nil)
            return unsafe (opened, Errno(rawValue: errno))
        }
        switch unsafe opened {
        case nil: throw .init(.system(openError, at: source))
        case let tree?:
            return try AggregateError.withCleanup(
                { () throws(FileError) -> Totals in try unsafe readTotals(tree) },
                cleanup: { () throws(FileError) in try FileError.catching(as: FileError.system(source)) { () throws(Errno) in _ = try fileCall { unsafe fts_close(tree) } } },
                combine: FileError.combined)
        }
    }

    private func readTotals(_ tree: UnsafeMutablePointer<FTS>) throws(FileError) -> Totals {
        let entries = sequence(state: ()) { [self] _ -> Result<(size: Int64, file: FilePath)?, FileError>? in
            do throws(FileError) {
                try checkCancellation()
                errno = 0
                return switch (unsafe fts_read(tree), errno) {
                case (nil, 0): nil
                case (nil, let status): .failure(.init(.system(Errno(rawValue: status), at: source)))
                case (let node?, _):
                    switch (Int32(unsafe node.pointee.fts_info), unsafe node.pointee.fts_path) {
                    case (FTS_D, _), (FTS_DP, _): .success(nil)
                    case (_, nil): .failure(.init(.system(.ioError, at: source)))
                    case (let kind, let path?):
                        Result { () throws(FileError) in
                            let file = unsafe FilePath(platformString: path)
                            return (try FileError.catching(as: FileError.system(file)) { () throws(Errno) in try unsafe entrySize(node: node, kind: kind, path: path) }, file)
                        }
                    }
                }
            } catch { return .failure(error) }
        }
        return try FileError.catching {
            try entries.reduce(Totals(bytes: 0, files: 0)) { totals, entry in
                try entry.get().map { item in try FileError.catching(as: FileError.system(item.file)) { () throws(Errno) in try totals.including(size: item.size) } } ?? totals
            }
        }
    }

    private func entrySize(node: UnsafeMutablePointer<FTSENT>, kind: Int32, path: UnsafeMutablePointer<CChar>) throws(Errno) -> Int64 {
        switch kind {
        case FTS_F:
            switch unsafe node.pointee.fts_statp {
            case let metadata?: return measuresData ? unsafe metadata.pointee.st_size : 0
            case nil: throw .ioError
            }
        case FTS_SL, FTS_SLNONE:
            let target: Stat? = followsSourceLinks ? try unsafe Stat(path) : nil
            return target.flatMap { target in measuresData && target.type == .regular ? target.size : nil } ?? 0
        case FTS_DEFAULT: return 0
        case FTS_DNR, FTS_ERR, FTS_NS: throw Errno(rawValue: unsafe node.pointee.fts_errno)
        case FTS_DC: throw .tooManySymbolicLinkLevels
        default: throw .ioError
        }
    }

    // --- [PROGRESS]

    private static func byteUnits(_ bytes: UInt64) -> Int? { bytes > 0 ? Int(exactly: bytes) : nil }

    private func advance(_ copied: off_t, stage: Int32) {
        switch progress {
        case nil: ()
        case let progress?:
            let previous = finished.load(ordering: .relaxed)
            let bytes = previous + min(UInt64(clamping: copied), progress.totalByteCount - previous)
            switch stage {
            case COPYFILE_FINISH:
                finished.store(bytes, ordering: .relaxed)
                progress.completedFileCount = min(progress.completedFileCount + 1, progress.totalFileCount)
            default: ()
            }
            advance(to: bytes, through: progress)
        }
    }

    private func advance(to bytes: UInt64, through progress: ProgressManager) {
        let spent: Duration = elapsed()
        let byteTotal = progress.totalByteCount
        let fileCount = progress.completedFileCount
        progress.completedByteCount = bytes
        progress.setCounts { completed, _ in completed = Self.byteUnits(byteTotal) == nil ? fileCount : Int(clamping: bytes) }
        switch bytes == 0 ? nil : UInt64(exactly: (Double(bytes) / (spent / .seconds(1))).rounded(.towardZero)) {
        case let throughput?:
            progress.throughput = throughput
            progress.estimatedTimeRemaining = spent * (Double(byteTotal - bytes) / Double(bytes))
        case nil: ()
        }
    }

    // --- [TRANSFER]

    func copy() throws(FileError) {
        try checkCancellation()
        let expected = try progress.map { (progress: ProgressManager) throws(FileError) -> Totals in
            let measured = try totals
            progress.totalByteCount = measured.bytes
            progress.totalFileCount = measured.files
            progress.setCounts { _, total in total = Self.byteUnits(measured.bytes) ?? max(measured.files, 1) }
            return measured
        }
        try checkCancellation()
        let allocated = unsafe copyfile_state_alloc()
        switch unsafe allocated {
        case nil: throw .init(.system(Errno(rawValue: errno), at: source))
        case let state?:
            try AggregateError.withCleanup(
                { () throws(FileError) in try unsafe executeCopy(state: state) },
                cleanup: { () throws(FileError) in try FileError.catching(as: FileError.system(destination)) { () throws(Errno) in _ = try fileCall { unsafe copyfile_state_free(state) } } },
                combine: FileError.combined)
        }
        switch (progress, expected) {
        case (let progress?, let expected?):
            progress.completedFileCount = expected.files
            advance(to: expected.bytes, through: progress)
            switch expected.files {
            case 0: progress.complete(count: 1)
            default: ()
            }
        default: ()
        }
    }

    private func executeCopy(state: copyfile_state_t) throws(FileError) {
        let callback: copyfile_callback_t = { what, stage, state, from, to, context in
            let error = Errno(rawValue: errno)
            let owner = unsafe context.map { address in unsafe Unmanaged<Copying>.fromOpaque(address).takeUnretainedValue() }
            return owner.map { copying in unsafe copying.receiveCopyEvent(what, stage: stage, state: state, from: from, to: to, error: error) } ?? COPYFILE_QUIT
        }
        let callbackPointer = withUnsafeBytes(of: callback) { bytes in unsafe bytes.loadUnaligned(as: UnsafeRawPointer.self) }
        try FileError.catching(as: FileError.system(source)) { () throws(Errno) in
            _ = try fileCall { unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), callbackPointer) }
            _ = try fileCall { unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque()) }
        }
        try checkCancellation()
        let (status, code) = unsafe source.withPlatformString { from in
            unsafe destination.withPlatformString { to in
                errno = 0
                let status = unsafe copyfile(from, to, state, options.rawValue)
                return (status, errno)
            }
        }
        let outcome: Result<Void, FileError> =
            switch (failure.withLock({ $0 }), status) {
            case (let failure?, _): .failure(failure)
            case (nil, ..<0): .failure(.init(.copyFailed(from: source, to: destination, cause: code == 0 ? .ioError : Errno(rawValue: code))))
            default: .success(())
            }
        try outcome.get()
    }

    private func receiveCopyEvent(_ what: Int32, stage: Int32, state: copyfile_state_t?, from: UnsafePointer<CChar>?, to: UnsafePointer<CChar>?, error: Errno) -> Int32 {
        let action = Result { () throws(Errno) -> Int32 in
            switch (what, stage, ignoreExtendedAttribute) {
            case (COPYFILE_COPY_XATTR, let phase, let ignore?) where phase == COPYFILE_START || phase == COPYFILE_ERR && !options.contains(.unpack):
                var attribute: UnsafePointer<CChar>?
                let status = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &attribute)
                let ignored = status == 0 && (unsafe attribute.map { name in ignore(unsafe String(cString: name)) }) == true
                return switch stage {
                case COPYFILE_START where ignored: COPYFILE_SKIP
                case COPYFILE_START where status == 0: COPYFILE_CONTINUE
                case COPYFILE_START: throw Errno(rawValue: errno)
                case COPYFILE_ERR where ignored: COPYFILE_CONTINUE
                default: throw error
                }
            case (_, COPYFILE_ERR, _): throw error
            default: return COPYFILE_CONTINUE
            }
        }
        let isCancelled = cancelled.load(ordering: .relaxed)
        switch (action, what, stage) {
        case (.failure(let error), _, _):
            let failed = FileError(
                .copyFailed(
                    from: unsafe from.map { path in unsafe FilePath(platformString: path) } ?? source, to: unsafe to.map { path in unsafe FilePath(platformString: path) } ?? destination,
                    cause: error.rawValue == 0 ? .ioError : error))
            failure.withLock { $0 = $0 ?? failed }
            return COPYFILE_QUIT
        case (.success, _, _) where isCancelled:
            failure.withLock { $0 = $0 ?? .init(.copyInterrupted(from: source, to: destination)) }
            return COPYFILE_QUIT
        case (.success(let action), COPYFILE_COPY_DATA, COPYFILE_PROGRESS), (.success(let action), COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
            var copied: off_t = 0
            switch unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) {
            case 0: advance(copied, stage: stage)
            default: ()
            }
            return action
        case (.success(let action), _, _): return action
        }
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

    public init(inode: Inode, fileSystemOf path: FilePath) throws(Errno) {
        var fileSystem = statfs()
        _ = try fileCall { unsafe path.withPlatformString { path in unsafe statfs(path, &fileSystem) } }
        let capacity = Int(MAXPATHLEN)
        self = try withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) { buffer throws(Errno) -> FilePath in
            switch buffer.baseAddress {
            case nil: throw .ioError
            case let base?:
                _ = try fileCall { unsafe fsgetpath(base, capacity, &fileSystem.f_fsid, inode.rawValue) }
                return unsafe FilePath(platformString: base)
            }
        }
    }

    package var url: URL { unsafe withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil) } }

    public func setFlags(_ flags: FileFlags) throws(Errno) { _ = try fileCall { unsafe withPlatformString { path in unsafe chflags(path, flags.rawValue) } } }

    public func rename(
        to destination: FilePath, relativeTo directory: FileDescriptor? = nil, destinationRelativeTo destinationDirectory: FileDescriptor? = nil, options: RenameOptions = []
    ) throws(Errno) {
        _ = try fileCall {
            unsafe withPlatformString { source in
                unsafe destination.withPlatformString { target in
                    unsafe renameatx_np(directory?.rawValue ?? AT_FDCWD, source, (destinationDirectory ?? directory)?.rawValue ?? AT_FDCWD, target, options.rawValue)
                }
            }
        }
    }

    @concurrent public func copy(
        to destination: FilePath, options: CopyOptions, ignoreExtendedAttribute: (@Sendable (String) -> Bool)? = nil, subprogress: consuming Subprogress? = nil,
        clock: some Clock<Duration> & Sendable = ContinuousClock()
    ) async throws(FileError) {
        let validation: Result<Void, FileError> =
            switch ignoreExtendedAttribute {
            case .some where !options.isDisjoint(with: [.clone, .cloneForce]): .failure(.init(.system(.invalidArgument, at: self)))
            case .some, nil: .success(())
            }
        try validation.get()
        let progress: ProgressManager? =
            switch consume subprogress {
            case .some(let subprogress): subprogress.start(totalCount: nil)
            case .none: nil
            }
        let start = clock.now
        let copying = Copying(self, to: destination, options: options, ignoreExtendedAttribute: ignoreExtendedAttribute, progress: progress) { start.duration(to: clock.now) }
        try await withTaskExecutorPreference(Copying.queue) { () async throws(FileError) -> Void in
            try await withTaskCancellationHandler { () async throws(FileError) -> Void in
                try copying.copy()
            } onCancel: {
                copying.cancelled.store(true, ordering: .relaxed)
            }
        }
    }
}
