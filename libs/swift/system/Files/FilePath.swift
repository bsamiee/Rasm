import Darwin
import Errors
package import Foundation
import Synchronization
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
    let failure = Mutex<FileError?>(nil)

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
        get throws(FileError) {
            let root = try Result { () throws(Errno) in try source.stat(followTargetSymlink: followsSourceLinks) }
                .mapError { error in FileError(file: source.url, error) }
                .get()
            if root.type == .directory { return options.contains(.recursive) ? try treeTotals() : Totals() }
            let size = measuresData && root.type == .regular ? root.size : 0
            guard let bytes = UInt64(exactly: size) else { throw FileError(file: source.url, Errno.overflow) }
            return Totals(bytes: bytes, files: 1)
        }
    }

    private func treeTotals() throws(FileError) -> Totals {
        let flags = FTS_NOCHDIR | FTS_PHYSICAL | (followsSourceLinks ? FTS_COMFOLLOW : 0)
        let (opened, openError) = unsafe source.withPlatformString { path in
            let opened = unsafe fts_open([UnsafeMutablePointer(mutating: path), nil], flags, nil)
            return unsafe (opened, Errno(rawValue: errno))
        }
        guard let tree = unsafe opened else { throw FileError(file: source.url, openError) }
        let measured = Result<Totals, FileError> { () throws(FileError) -> Totals in
            try unsafe readTotals(tree)
        }
        guard unsafe fts_close(tree) == 0 else {
            let closing = FileError(file: source.url, Errno(rawValue: errno))
            switch measured {
                case .success: throw closing
                case .failure(let error): throw FileError(file: source.url, AggregateError(first: error, remaining: [closing]))
            }
        }
        return try measured.get()
    }

    private func readTotals(_ tree: UnsafeMutablePointer<FTS>) throws(FileError) -> Totals {
        let measuresData = self.measuresData
        let followsSourceLinks = self.followsSourceLinks
        var totals = Totals()
        while true {
            try checkCancellation()
            errno = 0
            guard let node = unsafe fts_read(tree) else {
                let status = errno
                guard status == 0 else { throw FileError(file: source.url, Errno(rawValue: status)) }
                return totals
            }
            let kind = Int32(unsafe node.pointee.fts_info)
            if kind == FTS_D || kind == FTS_DP { continue }
            guard let path = unsafe node.pointee.fts_path else { throw FileError(file: source.url, Errno.ioError) }
            do throws(Errno) {
                let size: Int64
                switch kind {
                    case FTS_F:
                        guard let metadata = unsafe node.pointee.fts_statp else { throw .ioError }
                        size = measuresData ? unsafe metadata.pointee.st_size : 0
                    case FTS_SL, FTS_SLNONE:
                        let target: Stat? = followsSourceLinks ? try unsafe Stat(path) : nil
                        size = target.flatMap { target in measuresData && target.type == .regular ? target.size : nil } ?? 0
                    case FTS_DEFAULT:
                        size = 0
                    case FTS_DNR, FTS_ERR, FTS_NS:
                        throw Errno(rawValue: unsafe node.pointee.fts_errno)
                    case FTS_DC:
                        throw .tooManySymbolicLinkLevels
                    default:
                        throw .ioError
                }
                try totals.addFile(size: size)
            } catch {
                let file = unsafe FilePath(platformString: path)
                throw FileError(file: file.url, error)
            }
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

    private func checkCancellation() throws(FileError) {
        guard !cancelled.load(ordering: .relaxed) else { throw FileError(file: source.url, reason: .cancelled) }
    }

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
        guard let state = unsafe copyfile_state_alloc() else {
            throw FileError(file: source.url, Errno(rawValue: errno))
        }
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
                    let failed = FileError(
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
        let copyError: Errno? =
            switch (callbackStatus, contextStatus) {
                case (0, 0):
                    unsafe source.withPlatformString { from in
                        unsafe destination.withPlatformString { to in
                            unsafe copyfile(from, to, state, options.rawValue) == 0 ? nil : Errno(rawValue: errno)
                        }
                    }
                default:
                    Errno(rawValue: errno)
            }
        let closeError: Errno? = unsafe copyfile_state_free(state) == 0 ? nil : Errno(rawValue: errno)
        let recorded: FileError? = failure.withLock { recorded in recorded }
        let failed: FileError? =
            switch (copyError, cancelled.load(ordering: .relaxed), recorded) {
                case (nil, _, _): nil
                case (_, true, _): FileError(file: source.url, reason: .cancelled)
                case (_, false, let recorded?): recorded
                case (let error?, false, nil): FileError(file: source.url, reason: .copyFailed(to: destination, cause: error as NSError))
            }
        switch (failed, closeError) {
            case (nil, nil):
                guard let progress, let expected else { return }
                progress.completedFileCount = expected.files
                advance(to: expected.bytes, through: progress)
                if expected.files == 0 { progress.complete(count: 1) }
            case (let failed?, nil): throw failed
            case (nil, let closing?): throw FileError(file: destination.url, closing)
            case (let failed?, let closing?): throw FileError(file: source.url, AggregateError(first: failed, remaining: [FileError(file: destination.url, closing)]))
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
        let size = Int(MAXPATHLEN)
        var buffer = [CChar](repeating: 0, count: size)
        guard unsafe fsgetpath(&buffer, size, &fileSystem.f_fsid, inode.rawValue) != -1 else { throw Errno(rawValue: errno) }
        self.init(platformString: buffer)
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
    ) async throws(FileError) {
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
        try await withTaskExecutorPreference(Copying.queue) { () async throws(FileError) -> Void in
            try await withTaskCancellationHandler { () async throws(FileError) -> Void in
                try copying.copy()
            } onCancel: {
                copying.cancelled.store(true, ordering: .relaxed)
            }
        }
    }
}
