import Darwin
import Encoding
package import Foundation
import SPI.Quarantine
import Synchronization
package import System

// --- [SERVICES] ------------------------------------------------------------------------

private final class Copying: Sendable {
    static let queue = DispatchQueue(label: String(reflecting: Copying.self), attributes: .concurrent)

    let source: FilePath
    let destination: FilePath
    let options: FilePath.CopyOptions
    let progress: ProgressManager?
    let elapsed: @Sendable () -> Duration
    let cancelled = Atomic<Bool>(false)
    let finished = Atomic<UInt64>(0)
    let failure = Mutex<FileFailure?>(nil)

    init(_ source: FilePath, to destination: FilePath, options: FilePath.CopyOptions, progress: ProgressManager?, elapsed: @escaping @Sendable () -> Duration) {
        (self.source, self.destination, self.options, self.progress, self.elapsed) = (source, destination, options, progress, elapsed)
    }

    var totals: (bytes: UInt64, files: Int) {
        get throws(FileFailure) {
            let root: Stat
            do { root = try source.stat(followTargetSymlink: !options.contains(.noFollowSource)) } catch { throw FileFailure(file: source.url, error) }
            guard root.type == .directory, options.contains(.recursive) else { return (root.type == .regular ? UInt64(root.size) : 0, root.type == .directory ? 0 : 1) }
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
            var unread: FileFailure?
            let entries = FileManager.default.enumerator(at: source.url, includingPropertiesForKeys: Array(keys)) { entry, error in
                unread = FileFailure(file: entry, error)
                return false
            }
            let urls: [URL] = (entries?.allObjects ?? []).compactMap { entry in entry as? URL }
            let values: [URLResourceValues]
            do {
                values = try urls.map { entry in try entry.resourceValues(forKeys: keys) }
            } catch {
                throw FileFailure(file: source.url, error)
            }
            if let unread { throw unread }
            return values.reduce(into: (bytes: UInt64(0), files: 0)) { totals, entry in
                totals.bytes += entry.isRegularFile == true ? UInt64(entry.fileSize ?? 0) : 0
                totals.files += entry.isDirectory == true ? 0 : 1
            }
        }
    }

    func advance(to bytes: UInt64) {
        guard let progress else { return }
        let spent: Duration = elapsed()
        progress.completedByteCount = bytes
        progress.setCounts { completed, _ in completed = Int(bytes) }
        guard bytes > 0, let throughput = UInt64(exactly: (Double(bytes) / (spent / .seconds(1))).rounded(.towardZero)) else { return }
        progress.throughput = throughput
        progress.estimatedTimeRemaining = spent * (Double(progress.totalByteCount - min(bytes, progress.totalByteCount)) / Double(bytes))
    }

    func copy() throws(FileFailure) {
        let expected: (bytes: UInt64, files: Int)? = try progress.map { (progress: ProgressManager) throws(FileFailure) -> (bytes: UInt64, files: Int) in
            let measured = try totals
            progress.totalByteCount = measured.bytes
            progress.totalFileCount = measured.files
            progress.setCounts { _, total in total = measured.bytes == 0 ? nil : Int(measured.bytes) }
            return measured
        }
        guard let state = unsafe copyfile_state_alloc() else { throw FileFailure(file: source.url, Errno(rawValue: errno)) }
        let callback: Int32 = unsafe copyfile_state_set(
            state,
            UInt32(COPYFILE_STATE_STATUS_CB),
            unsafeBitCast(
                { (what: Int32, stage: Int32, state: copyfile_state_t?, from: UnsafePointer<CChar>?, to: UnsafePointer<CChar>?, context: UnsafeMutableRawPointer?) -> Int32 in
                    let error = Errno(rawValue: errno)
                    guard let context = unsafe context else { return COPYFILE_QUIT }
                    let copying: Copying = unsafe Unmanaged<Copying>.fromOpaque(context).takeUnretainedValue()
                    var copied: off_t = 0
                    var attribute: UnsafePointer<CChar>?
                    _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
                    _ = unsafe copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &attribute)
                    let quarantine: Bool = unsafe attribute.map { name in unsafe strcmp(name, qtn_xattr_name) == 0 } == true
                    switch (copying.cancelled.load(ordering: .relaxed), what, stage) {
                        case (true, _, _): return COPYFILE_QUIT
                        case (false, COPYFILE_COPY_XATTR, COPYFILE_ERR) where quarantine && !copying.options.contains(.unpack): return COPYFILE_CONTINUE
                        case (false, _, COPYFILE_ERR):
                            let failed = FileFailure(
                                file: unsafe from.map { path in URL(filePath: unsafe String(cString: path)) } ?? copying.source.url,
                                reason: .copyFailed(to: unsafe to.map { path in unsafe FilePath(platformString: path) } ?? copying.destination, cause: error as NSError),
                            )
                            copying.failure.withLock { failure in failure = failure ?? failed }
                            return COPYFILE_QUIT
                        case (false, COPYFILE_COPY_DATA, COPYFILE_PROGRESS):
                            copying.advance(to: copying.finished.load(ordering: .relaxed) + UInt64(max(copied, 0)))
                            return COPYFILE_CONTINUE
                        case (false, COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
                            copying.progress?.completedFileCount += 1
                            copying.advance(to: copying.finished.add(UInt64(max(copied, 0)), ordering: .relaxed).newValue)
                            return COPYFILE_CONTINUE
                        case (false, _, _): return COPYFILE_CONTINUE
                    }
                } as copyfile_callback_t,
                to: UnsafeRawPointer.self,
            ),
        )
        let context: Int32 = unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque())
        let copied: Int32 =
            if callback == 0, context == 0 {
                unsafe source.withPlatformString { from in
                    unsafe destination.withPlatformString { to in unsafe copyfile(from, to, state, options.rawValue) }
                }
            } else {
                -1
            }
        let error = Errno(rawValue: errno)
        let freed: Int32 = unsafe copyfile_state_free(state)
        let closing = FileFailure(file: destination.url, Errno(rawValue: errno))
        let recorded: FileFailure? = failure.withLock { recorded in recorded }
        let failed: FileFailure? =
            switch (copied, cancelled.load(ordering: .relaxed), recorded) {
                case (0..., _, _): nil
                case (_, true, _): FileFailure(file: source.url, reason: .cancelled)
                case (_, false, let recorded?): recorded
                case (_, false, nil): FileFailure(file: source.url, reason: .copyFailed(to: destination, cause: error as NSError))
            }
        switch (failed, freed) {
            case (nil, 0):
                guard let progress, let expected else { return }
                progress.completedFileCount = expected.files
                advance(to: expected.bytes)
            case (let failed?, 0): throw failed
            case (nil, _): throw closing
            case (let failed?, _): throw FileFailure(file: source.url, AggregateError(first: failed, remaining: [closing]))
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
    package func copy(to destination: FilePath, options: CopyOptions, subprogress: consuming Subprogress? = nil, clock: some Clock<Duration> & Sendable = ContinuousClock()) async throws(FileFailure) {
        let progress: ProgressManager? =
            switch consume subprogress {
                case .some(let subprogress): subprogress.start(totalCount: nil)
                case .none: nil
            }
        let start = clock.now
        let copying = Copying(self, to: destination, options: options, progress: progress) { start.duration(to: clock.now) }
        try await withTaskExecutorPreference(Copying.queue) { () async throws(FileFailure) -> Void in
            try await withTaskCancellationHandler { () async throws(FileFailure) -> Void in
                try copying.copy()
            } onCancel: {
                copying.cancelled.store(true, ordering: .relaxed)
            }
        }
    }
}
