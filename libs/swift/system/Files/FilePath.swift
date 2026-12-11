internal import Darwin
package import Errors
package import Foundation
internal import Synchronization
package import System

// --- [SERVICES] ------------------------------------------------------------------------

private final class Copying: Sendable {
    // --- [STATE]

    private struct Totals {
        var bytes: UInt64 = 0
        var files: Int = 0

        mutating func addFile(size: Int64) throws(Errno) {
            guard let size = UInt64(exactly: size) else { throw .overflow }
            let bytes = self.bytes.addingReportingOverflow(size)
            let files = self.files.addingReportingOverflow(1)
            guard !bytes.overflow, !files.overflow else { throw .overflow }
            (self.bytes, self.files) = (bytes.partialValue, files.partialValue)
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
        _ source: FilePath,
        to destination: FilePath,
        options: FilePath.CopyOptions,
        ignoreExtendedAttribute: (@Sendable (String) -> Bool)?,
        progress: ProgressManager?,
        elapsed: @escaping @Sendable () -> Duration,
    ) {
        self.source = source
        self.destination = destination
        self.options = options
        self.ignoreExtendedAttribute = ignoreExtendedAttribute
        self.progress = progress
        self.elapsed = elapsed
    }

    // --- [MEASUREMENT]

    private var followsSourceLinks: Bool {
        options.isDisjoint(with: [.noFollowSource, .clone, .cloneForce])
    }

    private var measuresData: Bool {
        options.isDisjoint(with: [.pack, .unpack]) && !options.isDisjoint(with: [.data, .dataSparse, .clone, .cloneForce])
    }

    private var totals: Totals {
        get throws(DomainError<FileReason>) {
            let root = try statSource()
            if root.type == .directory { return options.contains(.recursive) ? try treeTotals() : Totals() }
            let size = measuresData && root.type == .regular ? root.size : 0
            guard let bytes = UInt64(exactly: size) else { throw DomainError<FileReason>(file: source.url, Errno.overflow) }
            return Totals(bytes: bytes, files: 1)
        }
    }

    private func statSource() throws(DomainError<FileReason>) -> Stat {
        do throws(Errno) {
            return try source.stat(followTargetSymlink: followsSourceLinks)
        } catch {
            throw DomainError<FileReason>(file: source.url, error)
        }
    }

    private func treeTotals() throws(DomainError<FileReason>) -> Totals {
        let flags = FTS_NOCHDIR | FTS_PHYSICAL | (followsSourceLinks ? FTS_COMFOLLOW : 0)
        let (opened, openError) = unsafe source.withPlatformString { path in
            let opened = unsafe fts_open([UnsafeMutablePointer(mutating: path), nil], flags, nil)
            return unsafe (opened, Errno(rawValue: errno))
        }
        guard let tree = unsafe opened else { throw DomainError<FileReason>(file: source.url, openError) }
        return try AggregateError.withCleanup(
            { () throws(DomainError<FileReason>) -> Totals in try unsafe readTotals(tree) },
            cleanup: { () throws(DomainError<FileReason>) in
                guard unsafe fts_close(tree) == 0 else { throw DomainError<FileReason>(file: source.url, Errno(rawValue: errno)) }
            },
            combine: { primary, closing in DomainError<FileReason>(file: source.url, AggregateError(first: primary, remaining: [closing])) },
        )
    }

    private func readTotals(_ tree: UnsafeMutablePointer<FTS>) throws(DomainError<FileReason>) -> Totals {
        let entries = sequence(state: ()) { [self] _ -> Result<(size: Int64, file: URL)?, DomainError<FileReason>>? in
            do throws(DomainError<FileReason>) {
                try checkCancellation()
            } catch {
                return .failure(error)
            }
            errno = 0
            guard let node = unsafe fts_read(tree) else {
                let status = errno
                return status == 0 ? nil : .failure(DomainError<FileReason>(file: source.url, Errno(rawValue: status)))
            }
            let kind = Int32(unsafe node.pointee.fts_info)
            if kind == FTS_D || kind == FTS_DP { return .success(nil) }
            guard let path = unsafe node.pointee.fts_path else { return .failure(DomainError<FileReason>(file: source.url, Errno.ioError)) }
            let file = unsafe FilePath(platformString: path).url
            do throws(Errno) {
                return .success((size: try unsafe entrySize(node: node, kind: kind, path: path), file: file))
            } catch {
                return .failure(DomainError<FileReason>(file: file, error))
            }
        }
        var totals = Totals()
        for entry in entries {
            guard let item = try entry.get() else { continue }
            do throws(Errno) {
                try totals.addFile(size: item.size)
            } catch {
                throw DomainError<FileReason>(file: item.file, error)
            }
        }
        return totals
    }

    private func entrySize(node: UnsafeMutablePointer<FTSENT>, kind: Int32, path: UnsafeMutablePointer<CChar>) throws(Errno) -> Int64 {
        switch kind {
            case FTS_F:
                guard let metadata = unsafe node.pointee.fts_statp else { throw .ioError }
                return measuresData ? unsafe metadata.pointee.st_size : 0
            case FTS_SL, FTS_SLNONE:
                let target: Stat? = followsSourceLinks ? try unsafe Stat(path) : nil
                return target.flatMap { target in measuresData && target.type == .regular ? target.size : nil } ?? 0
            case FTS_DEFAULT:
                return 0
            case FTS_DNR, FTS_ERR, FTS_NS:
                throw Errno(rawValue: unsafe node.pointee.fts_errno)
            case FTS_DC:
                throw .tooManySymbolicLinkLevels
            default:
                throw .ioError
        }
    }

    // --- [PROGRESS]

    private static func byteUnits(_ bytes: UInt64) -> Int? {
        bytes > 0 ? Int(exactly: bytes) : nil
    }

    private func advance(_ copied: off_t, stage: Int32) {
        guard let progress else { return }
        let previous = finished.load(ordering: .relaxed)
        let bytes = previous + min(UInt64(clamping: copied), progress.totalByteCount - previous)
        if stage == COPYFILE_FINISH {
            finished.store(bytes, ordering: .relaxed)
            if progress.completedFileCount < progress.totalFileCount { progress.completedFileCount += 1 }
        }
        advance(to: bytes, through: progress)
    }

    private func advance(to bytes: UInt64, through progress: ProgressManager) {
        let spent: Duration = elapsed()
        let byteTotal = progress.totalByteCount
        let fileCount = progress.completedFileCount
        progress.completedByteCount = bytes
        progress.setCounts { completed, _ in completed = Self.byteUnits(byteTotal) == nil ? fileCount : Int(clamping: bytes) }
        guard bytes > 0, let throughput = UInt64(exactly: (Double(bytes) / (spent / .seconds(1))).rounded(.towardZero)) else { return }
        progress.throughput = throughput
        progress.estimatedTimeRemaining = spent * (Double(byteTotal - bytes) / Double(bytes))
    }

    // --- [TRANSFER]

    private func checkCancellation() throws(DomainError<FileReason>) {
        guard !cancelled.load(ordering: .relaxed) else { throw DomainError<FileReason>(file: source.url, reason: .cancelled) }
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
        guard let state = unsafe copyfile_state_alloc() else {
            throw DomainError<FileReason>(file: source.url, Errno(rawValue: errno))
        }
        try AggregateError.withCleanup(
            { () throws(DomainError<FileReason>) in
                let copyError = unsafe executeCopy(state: state)
                let recorded: DomainError<FileReason>? = failure.withLock { recorded in recorded }
                let failed: DomainError<FileReason>? =
                    switch (copyError, cancelled.load(ordering: .relaxed), recorded) {
                        case (nil, _, _): nil
                        case (_, true, _): DomainError<FileReason>(file: source.url, reason: .cancelled)
                        case (_, false, let recorded?): recorded
                        case (let error?, false, nil): DomainError<FileReason>(file: source.url, reason: .copyFailed(to: destination, cause: error as NSError))
                    }
                if let failed { throw failed }
            },
            cleanup: { () throws(DomainError<FileReason>) in
                guard unsafe copyfile_state_free(state) == 0 else { throw DomainError<FileReason>(file: destination.url, Errno(rawValue: errno)) }
            },
            combine: { primary, closing in DomainError<FileReason>(file: source.url, AggregateError(first: primary, remaining: [closing])) },
        )
        guard let progress, let expected else { return }
        progress.completedFileCount = expected.files
        advance(to: expected.bytes, through: progress)
        if expected.files == 0 { progress.complete(count: 1) }
    }

    private func executeCopy(state: copyfile_state_t) -> Errno? {
        let callback: copyfile_callback_t = { what, stage, state, from, to, context in
            let error = Errno(rawValue: errno)
            guard let context = unsafe context else { return COPYFILE_QUIT }
            let copying: Copying = unsafe Unmanaged<Copying>.fromOpaque(context).takeUnretainedValue()
            var copied: off_t = 0
            var attribute: UnsafePointer<CChar>?
            _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &attribute)
            let ignored: Bool = unsafe attribute.map { name in copying.ignoreExtendedAttribute?(unsafe String(cString: name)) == true } == true
            switch (copying.cancelled.load(ordering: .relaxed), what, stage) {
                case (true, _, _):
                    return COPYFILE_QUIT
                case (false, COPYFILE_COPY_XATTR, COPYFILE_ERR) where ignored && !copying.options.contains(.unpack):
                    return COPYFILE_CONTINUE
                case (false, _, COPYFILE_ERR):
                    let failed = DomainError<FileReason>(
                        file: unsafe from.map { path in URL(filePath: unsafe String(cString: path)) } ?? copying.source.url,
                        reason: .copyFailed(to: unsafe to.map { path in unsafe FilePath(platformString: path) } ?? copying.destination, cause: error as NSError),
                    )
                    copying.failure.withLock { failure in failure = failure ?? failed }
                    return COPYFILE_QUIT
                case (false, COPYFILE_COPY_DATA, COPYFILE_PROGRESS), (false, COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
                    copying.advance(copied, stage: stage)
                    return COPYFILE_CONTINUE
                case (false, _, _):
                    return COPYFILE_CONTINUE
            }
        }
        let callbackPointer = withUnsafeBytes(of: callback) { bytes in unsafe bytes.loadUnaligned(as: UnsafeRawPointer.self) }
        let callbackStatus: Int32 = unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), callbackPointer)
        let contextStatus: Int32 =
            callbackStatus == 0
            ? unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque())
            : -1
        return switch (callbackStatus, contextStatus) {
            case (0, 0):
                unsafe source.withPlatformString { from in
                    unsafe destination.withPlatformString { to in
                        unsafe copyfile(from, to, state, options.rawValue) == 0 ? nil : Errno(rawValue: errno)
                    }
                }
            default:
                Errno(rawValue: errno)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilePath {
    // --- [OPTIONS]

    package struct CopyOptions: OptionSet, Sendable {
        package static let acl = Self(rawValue: copyfile_flags_t(COPYFILE_ACL))
        package static let stat = Self(rawValue: copyfile_flags_t(COPYFILE_STAT))
        package static let extendedAttributes = Self(rawValue: copyfile_flags_t(COPYFILE_XATTR))
        package static let data = Self(rawValue: copyfile_flags_t(COPYFILE_DATA))
        package static let security = Self(rawValue: copyfile_flags_t(COPYFILE_SECURITY))
        package static let metadata = Self(rawValue: copyfile_flags_t(COPYFILE_METADATA))
        package static let all = Self(rawValue: copyfile_flags_t(COPYFILE_ALL))
        package static let recursive = Self(rawValue: copyfile_flags_t(COPYFILE_RECURSIVE))
        package static let exclusive = Self(rawValue: copyfile_flags_t(COPYFILE_EXCL))
        package static let noFollowSource = Self(rawValue: copyfile_flags_t(COPYFILE_NOFOLLOW_SRC))
        package static let noFollowDestination = Self(rawValue: copyfile_flags_t(COPYFILE_NOFOLLOW_DST))
        package static let noFollow = Self(rawValue: copyfile_flags_t(COPYFILE_NOFOLLOW))
        package static let move = Self(rawValue: copyfile_flags_t(COPYFILE_MOVE))
        package static let unlink = Self(rawValue: copyfile_flags_t(COPYFILE_UNLINK))
        package static let pack = Self(rawValue: copyfile_flags_t(COPYFILE_PACK))
        package static let unpack = Self(rawValue: copyfile_flags_t(COPYFILE_UNPACK))
        package static let clone = Self(rawValue: copyfile_flags_t(COPYFILE_CLONE))
        package static let cloneForce = Self(rawValue: copyfile_flags_t(COPYFILE_CLONE_FORCE))
        package static let runInPlace = Self(rawValue: copyfile_flags_t(COPYFILE_RUN_IN_PLACE))
        package static let dataSparse = Self(rawValue: copyfile_flags_t(COPYFILE_DATA_SPARSE))
        package static let preserveDestinationTracked = Self(rawValue: copyfile_flags_t(COPYFILE_PRESERVE_DST_TRACKED))
        package static let verbose = Self(rawValue: copyfile_flags_t(COPYFILE_VERBOSE))

        package let rawValue: copyfile_flags_t

        package init(rawValue: copyfile_flags_t) {
            self.rawValue = rawValue
        }
    }

    package struct RenameOptions: OptionSet, Sendable {
        package static let seclude = Self(rawValue: UInt32(RENAME_SECLUDE))
        package static let swap = Self(rawValue: UInt32(RENAME_SWAP))
        package static let exclusive = Self(rawValue: UInt32(RENAME_EXCL))
        package static let noFollowAny = Self(rawValue: UInt32(RENAME_NOFOLLOW_ANY))
        package static let resolveBeneath = Self(rawValue: UInt32(RENAME_RESOLVE_BENEATH))

        package let rawValue: UInt32

        package init(rawValue: UInt32) {
            self.rawValue = rawValue
        }
    }

    // --- [IDENTITY]

    package var url: URL {
        URL(filePath: self) ?? URL(filePath: string)
    }

    package init(inode: Inode, fileSystemOf path: FilePath) throws(Errno) {
        var fileSystem = statfs()
        let stated: Int32 = unsafe path.withPlatformString { path in unsafe statfs(path, &fileSystem) }
        guard stated == 0 else { throw Errno(rawValue: errno) }
        let capacity = Int(MAXPATHLEN)
        self = try withUnsafeTemporaryAllocation(of: CChar.self, capacity: capacity) { buffer throws(Errno) -> FilePath in
            guard let base = buffer.baseAddress else { throw .ioError }
            unsafe buffer.initialize(repeating: 0)
            defer { unsafe buffer.deinitialize() }
            guard unsafe fsgetpath(base, capacity, &fileSystem.f_fsid, inode.rawValue) != -1 else { throw Errno(rawValue: errno) }
            return unsafe FilePath(platformString: base)
        }
    }

    package func setFlags(_ flags: UInt32) throws(Errno) {
        let status: Int32 = unsafe withPlatformString { path in unsafe chflags(path, flags) }
        guard status == 0 else { throw Errno(rawValue: errno) }
    }

    // --- [TRANSFER]

    package func rename(
        to destination: FilePath,
        relativeTo directory: FileDescriptor? = nil,
        destinationRelativeTo destinationDirectory: FileDescriptor? = nil,
        options: RenameOptions = [],
    ) throws(Errno) {
        let renamed: Int32 = unsafe withPlatformString { source in
            unsafe destination.withPlatformString { target in
                unsafe renameatx_np(directory?.rawValue ?? AT_FDCWD, source, (destinationDirectory ?? directory)?.rawValue ?? AT_FDCWD, target, options.rawValue)
            }
        }
        guard renamed == 0 else { throw Errno(rawValue: errno) }
    }

    @concurrent
    package func copy(
        to destination: FilePath,
        options: CopyOptions,
        ignoreExtendedAttribute: (@Sendable (String) -> Bool)? = nil,
        subprogress: consuming Subprogress? = nil,
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws(DomainError<FileReason>) {
        let progress: ProgressManager? =
            switch consume subprogress {
                case .some(let subprogress): subprogress.start(totalCount: nil)
                case .none: nil
            }
        let start = clock.now
        let copying = Copying(
            self,
            to: destination,
            options: options,
            ignoreExtendedAttribute: ignoreExtendedAttribute,
            progress: progress,
        ) { start.duration(to: clock.now) }
        try await withTaskExecutorPreference(Copying.queue) { () async throws(DomainError<FileReason>) -> Void in
            try await withTaskCancellationHandler { () async throws(DomainError<FileReason>) -> Void in
                try copying.copy()
            } onCancel: {
                copying.cancelled.store(true, ordering: .relaxed)
            }
        }
    }
}
