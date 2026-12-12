internal import Darwin
public import Encoding
public import Foundation
internal import Synchronization
public import System

// --- [SERVICES] ------------------------------------------------------------------------

private final class Copying: Sendable {
    // --- [STATE]

    private struct Totals {
        let bytes: UInt64
        let files: Int

        func including(size: Int64) throws(Errno) -> Self {
            let addedBytes = bytes.addingReportingOverflow(UInt64(clamping: size))
            let addedFile = files.addingReportingOverflow(1)
            return switch (addedBytes.overflow || addedFile.overflow ? -1 : size) {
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
    let failure = Mutex<DomainError<FileReason>?>(nil)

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

    // --- [MEASUREMENT]

    private var followsSourceLinks: Bool { options.isDisjoint(with: [.noFollowSource, .clone, .cloneForce]) }

    private var measuresData: Bool { options.isDisjoint(with: [.pack, .unpack]) && !options.isDisjoint(with: [.data, .dataSparse, .clone, .cloneForce]) }

    private var totals: Totals {
        get throws(DomainError<FileReason>) {
            let root = try statSource()
            return switch root.type {
            case .directory where options.contains(.recursive): try treeTotals()
            case .directory: Totals(bytes: 0, files: 0)
            default: try DomainError<FileReason>.catching(subject: source.string) { try Totals(bytes: 0, files: 0).including(size: measuresData && root.type == .regular ? root.size : 0) }
            }
        }
    }

    private func statSource() throws(DomainError<FileReason>) -> Stat {
        try DomainError<FileReason>.catching(subject: source.url.path(percentEncoded: false)) { try source.stat(followTargetSymlink: followsSourceLinks) }
    }

    private func treeTotals() throws(DomainError<FileReason>) -> Totals {
        let flags = FTS_NOCHDIR | FTS_PHYSICAL | (followsSourceLinks ? FTS_COMFOLLOW : 0)
        let (opened, openError) = unsafe source.withPlatformString { path in
            let opened = unsafe fts_open([UnsafeMutablePointer(mutating: path), nil], flags, nil)
            return unsafe (opened, Errno(rawValue: errno))
        }
        switch unsafe opened {
        case nil: throw .init(file: source.url, openError)
        case let tree?:
            return try AggregateError.withCleanup(
                { () throws(DomainError<FileReason>) -> Totals in try unsafe readTotals(tree) },
                cleanup: { () throws(DomainError<FileReason>) in try DomainError<FileReason>.catching(subject: source.string) { _ = try fileCall { unsafe fts_close(tree) } } },
                combine: { primary, closing in DomainError<FileReason>(file: source.url, AggregateError(first: primary, remaining: [closing])) })
        }
    }

    private func readTotals(_ tree: UnsafeMutablePointer<FTS>) throws(DomainError<FileReason>) -> Totals {
        let entries = sequence(state: ()) { [self] _ -> Result<(size: Int64, file: URL)?, DomainError<FileReason>>? in
            do throws(DomainError<FileReason>) {
                try checkCancellation()
                errno = 0
                return switch (unsafe fts_read(tree), errno) {
                case (nil, 0): nil
                case (nil, let status): .failure(.init(file: source.url, Errno(rawValue: status)))
                case (let node?, _):
                    switch (Int32(unsafe node.pointee.fts_info), unsafe node.pointee.fts_path) {
                    case (FTS_D, _), (FTS_DP, _): .success(nil)
                    case (_, nil): .failure(.init(file: source.url, Errno.ioError))
                    case let (kind, path?):
                        Result { () throws(DomainError<FileReason>) in
                            let file = unsafe FilePath(platformString: path).url
                            let size = try DomainError<FileReason>.catching(subject: file.path(percentEncoded: false)) { try unsafe entrySize(node: node, kind: kind, path: path) }
                            return (size, file)
                        }
                    }
                }
            } catch { return .failure(error) }
        }
        return try DomainError<FileReason>.catching(subject: source.string) {
            try entries.reduce(Totals(bytes: 0, files: 0)) { totals, entry in
                try entry.get().map { item in try DomainError<FileReason>.catching(subject: item.file.path(percentEncoded: false)) { try totals.including(size: item.size) } } ?? totals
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
        _ = progress.map { progress in
            let previous = finished.load(ordering: .relaxed)
            let bytes = previous + min(UInt64(clamping: copied), progress.totalByteCount - previous)
            switch stage {
            case COPYFILE_FINISH:
                finished.store(bytes, ordering: .relaxed)
                progress.completedFileCount = min(progress.completedFileCount + 1, progress.totalFileCount)
            default: break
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
        (bytes == 0 ? nil : UInt64(exactly: (Double(bytes) / (spent / .seconds(1))).rounded(.towardZero))).map { throughput in
            progress.throughput = throughput
            progress.estimatedTimeRemaining = spent * (Double(byteTotal - bytes) / Double(bytes))
        }
    }

    // --- [TRANSFER]

    private func checkCancellation() throws(DomainError<FileReason>) {
        let result: Result<Void, DomainError<FileReason>> = cancelled.load(ordering: .relaxed) ? .failure(.init(file: source.url, reason: .cancelled)) : .success(())
        try result.get()
    }

    func copy() throws(DomainError<FileReason>) {
        try checkCancellation()
        let expected = try progress.map { (progress: ProgressManager) throws(DomainError<FileReason>) -> Totals in
            let measured = try totals
            progress.totalByteCount = measured.bytes
            progress.totalFileCount = measured.files
            progress.setCounts { _, total in total = Self.byteUnits(measured.bytes) ?? max(measured.files, 1) }
            return measured
        }
        try checkCancellation()
        let allocated = unsafe copyfile_state_alloc()
        switch unsafe allocated {
        case nil: throw .init(file: source.url, Errno(rawValue: errno))
        case let state?:
            try AggregateError.withCleanup(
                { () throws(DomainError<FileReason>) in try unsafe executeCopy(state: state) },
                cleanup: { () throws(DomainError<FileReason>) in try DomainError<FileReason>.catching(subject: destination.string) { _ = try fileCall { unsafe copyfile_state_free(state) } } },
                combine: { primary, closing in DomainError<FileReason>(file: source.url, AggregateError(first: primary, remaining: [closing])) })
        }
        switch (progress, expected) {
        case let (progress?, expected?):
            progress.completedFileCount = expected.files
            advance(to: expected.bytes, through: progress)
            switch expected.files {
            case 0: progress.complete(count: 1)
            default: break
            }
        default: break
        }
    }

    private func executeCopy(state: copyfile_state_t) throws(DomainError<FileReason>) {
        let callback: copyfile_callback_t = { what, stage, state, from, to, context in
            let error = Errno(rawValue: errno)
            let owner = unsafe context.map { address in unsafe Unmanaged<Copying>.fromOpaque(address).takeUnretainedValue() }
            return owner.map { copying in unsafe copying.receiveCopyEvent(what, stage: stage, state: state, from: from, to: to, error: error) } ?? COPYFILE_QUIT
        }
        let callbackPointer = withUnsafeBytes(of: callback) { bytes in unsafe bytes.loadUnaligned(as: UnsafeRawPointer.self) }
        try DomainError<FileReason>.catching(subject: source.string) {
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
        switch (failure.withLock({ $0 }), status) {
        case (let failure?, _): throw failure
        case (nil, ..<0): throw .init(file: source.url, reason: .copyFailed(to: destination, cause: (code == 0 ? Errno.ioError : Errno(rawValue: code)) as NSError))
        default: break
        }
    }

    private func receiveCopyEvent(_ what: Int32, stage: Int32, state: copyfile_state_t?, from: UnsafePointer<CChar>?, to: UnsafePointer<CChar>?, error: Errno) -> Int32 {
        let action = Result { () throws(Errno) -> Int32 in
            switch (what, stage, ignoreExtendedAttribute) {
            case (COPYFILE_COPY_XATTR, let phase, let ignore?) where phase == COPYFILE_START || phase == COPYFILE_ERR && !options.contains(.unpack):
                var attribute: UnsafePointer<CChar>?
                let status = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &attribute)
                let ignored = status == 0 && (unsafe attribute.map { name in ignore(unsafe String(cString: name)) }) == true
                switch (stage, ignored, status) {
                case (COPYFILE_START, true, _): return COPYFILE_SKIP
                case (COPYFILE_START, false, 0), (COPYFILE_ERR, true, _): return COPYFILE_CONTINUE
                case (COPYFILE_START, false, _): throw Errno(rawValue: errno)
                default: throw error
                }
            case (_, COPYFILE_ERR, _): throw error
            default: return COPYFILE_CONTINUE
            }
        }
        switch (action, cancelled.load(ordering: .relaxed), what, stage) {
        case (.failure(let error), _, _, _):
            let failed = DomainError<FileReason>(
                file: unsafe from.map { path in unsafe FilePath(platformString: path).url } ?? source.url,
                reason: .copyFailed(to: unsafe to.map { path in unsafe FilePath(platformString: path) } ?? destination, cause: (error.rawValue == 0 ? Errno.ioError : error) as NSError))
            failure.withLock { $0 = $0 ?? failed }
            return COPYFILE_QUIT
        case (.success, true, _, _):
            failure.withLock { $0 = $0 ?? .init(file: source.url, reason: .copyInterrupted(to: destination)) }
            return COPYFILE_QUIT
        case (.success(let action), false, COPYFILE_COPY_DATA, COPYFILE_PROGRESS), (.success(let action), false, COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
            var copied: off_t = 0
            let status = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            switch status {
            case 0: advance(copied, stage: stage)
            default: break
            }
            return action
        case (.success(let action), false, _, _): return action
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilePath {
    // --- [OPTIONS]

    public struct CopyOptions: OptionSet, Sendable {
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

        public let rawValue: copyfile_flags_t

        public init(rawValue: copyfile_flags_t) { self.rawValue = rawValue }
    }

    public struct RenameOptions: OptionSet, Sendable {
        public static let seclude = Self(rawValue: UInt32(RENAME_SECLUDE))
        public static let swap = Self(rawValue: UInt32(RENAME_SWAP))
        public static let exclusive = Self(rawValue: UInt32(RENAME_EXCL))
        public static let noFollowAny = Self(rawValue: UInt32(RENAME_NOFOLLOW_ANY))
        public static let resolveBeneath = Self(rawValue: UInt32(RENAME_RESOLVE_BENEATH))

        public let rawValue: UInt32

        public init(rawValue: UInt32) { self.rawValue = rawValue }
    }

    // --- [IDENTITY]

    package var url: URL { unsafe withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil) } }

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

    public func setFlags(_ flags: UInt32) throws(Errno) { _ = try fileCall { unsafe withPlatformString { path in unsafe chflags(path, flags) } } }

    // --- [TRANSFER]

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
    ) async throws(DomainError<FileReason>) {
        switch (ignoreExtendedAttribute, options.isDisjoint(with: [.clone, .cloneForce])) {
        case (.some, false): throw .init(file: self.url, reason: .system(.invalidArgument))
        default: break
        }
        let progress: ProgressManager? =
            switch consume subprogress {
            case .some(let subprogress): subprogress.start(totalCount: nil)
            case .none: nil
            }
        let start = clock.now
        let copying = Copying(self, to: destination, options: options, ignoreExtendedAttribute: ignoreExtendedAttribute, progress: progress) { start.duration(to: clock.now) }
        try await withTaskExecutorPreference(Copying.queue) { () async throws(DomainError<FileReason>) -> Void in
            try await withTaskCancellationHandler { () async throws(DomainError<FileReason>) -> Void in
                try copying.copy()
            } onCancel: {
                copying.cancelled.store(true, ordering: .relaxed)
            }
        }
    }
}
