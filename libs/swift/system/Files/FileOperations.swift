import CoreServices
import Encoding
package import Foundation
import SPI.Quarantine
import Synchronization
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct VolumeInfo: Equatable, Sendable {
    package let fileSystemType: String
    package let mountPoint: FilePath
    package let device: String
    package let flags: UInt32
    package let blockSize: UInt32
    package let totalBytes: UInt64
    package let availableBytes: UInt64
    package let isReadOnly: Bool
    package let isLocal: Bool
}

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
            do { root = try source.stat(followTargetSymlink: !options.contains(.noFollowSource)) } catch { throw FileFailure(file: source.url, reason: .filesystem(error as NSError)) }
            guard root.type == .directory, options.contains(.recursive) else { return (root.type == .regular ? UInt64(root.size) : 0, root.type == .directory ? 0 : 1) }
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
            var unread: FileFailure?
            let entries = FileManager.default.enumerator(at: source.url, includingPropertiesForKeys: Array(keys)) { (entry: URL, error: any Error) -> Bool in
                unread = FileFailure(file: entry, reason: .filesystem(error as NSError))
                return false
            }
            let urls: [URL] = (entries?.allObjects ?? []).compactMap { entry in entry as? URL }
            let values: [URLResourceValues]
            do {
                values = try urls.map { entry in try entry.resourceValues(forKeys: keys) }
            } catch {
                throw FileFailure(file: source.url, reason: .filesystem(error as NSError))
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
        guard let state = unsafe copyfile_state_alloc() else { throw FileFailure(file: source.url, reason: .filesystem(Errno(rawValue: errno) as NSError)) }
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
                                reason: .uncopied(to: unsafe to.map { path in unsafe FilePath(platformString: path) } ?? copying.destination, cause: error as NSError),
                            )
                            copying.failure.withLock { failure in failure = failure ?? failed }
                            return COPYFILE_QUIT
                        case (false, COPYFILE_COPY_DATA, COPYFILE_PROGRESS):
                            copying.advance(to: copying.finished.load(ordering: .relaxed) + UInt64(copied))
                            return COPYFILE_CONTINUE
                        case (false, COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
                            copying.progress?.completedFileCount += 1
                            copying.advance(to: copying.finished.add(UInt64(copied), ordering: .relaxed).newValue)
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
        let closing = FileFailure(file: destination.url, reason: .filesystem(Errno(rawValue: errno) as NSError))
        let recorded: FileFailure? = failure.withLock { recorded in recorded }
        let failed: FileFailure? =
            switch (copied, cancelled.load(ordering: .relaxed), recorded) {
                case (0..., _, _): nil
                case (_, true, _): FileFailure(file: source.url, reason: .cancelled)
                case (_, false, let recorded?): recorded
                case (_, false, nil): FileFailure(file: source.url, reason: .uncopied(to: destination, cause: error as NSError))
            }
        switch (failed, freed) {
            case (nil, 0):
                guard let progress, let expected else { return }
                progress.completedFileCount = expected.files
                advance(to: expected.bytes)
            case (let failed?, 0): throw failed
            case (nil, _): throw closing
            case (let failed?, _): throw FileFailure(file: source.url, reason: .filesystem(AggregateError(first: failed, remaining: [closing]) as NSError))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    package var filePath: FilePath {
        FilePath(self) ?? FilePath(path(percentEncoded: false))
    }

    package func ifPresent<Value, Failure: Error>(_ read: () throws(Failure) -> Value) throws(Failure) -> Value? {
        do {
            return try read()
        } catch {
            return switch error as any Error {
                case CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile, .noSuchFileOrDirectory as Errno: nil
                default: throw error
            }
        }
    }

    package func canonical() throws(Errno) -> URL {
        guard let resolved = unsafe realpath(path(percentEncoded: false), nil) else { throw Errno(rawValue: errno) }
        defer { unsafe free(resolved) }
        return URL(filePath: unsafe String(cString: resolved))
    }

    package func writeAtomically(_ data: Data, permissions: FilePermissions = .ownerReadWrite) throws(FileFailure) {
        let directory = deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw FileFailure(file: directory, reason: .filesystem(error as NSError))
        }
        let staging = directory.appending(component: ".\(lastPathComponent).\(UUID().uuidString).tmp")
        let stagingPath = staging.filePath
        do {
            let descriptor = try FileDescriptor.open(stagingPath, .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec], permissions: permissions)
            do {
                try descriptor.closeAfter {
                    try descriptor.writeAll(data)
                    guard fchmod(descriptor.rawValue, permissions.rawValue) == 0 else { throw Errno(rawValue: errno) }
                    guard fcntl(descriptor.rawValue, F_FULLFSYNC) != -1 else { throw Errno(rawValue: errno) }
                }
                try stagingPath.rename(to: filePath)
            } catch {
                _ = unsafe unlink(stagingPath.string)
                throw error
            }
        } catch {
            throw FileFailure(file: self, reason: .filesystem(error as NSError))
        }
    }

    package static func withTemporaryDirectory<Value>(
        prefix: String = "rasm",
        _ body: (URL) async throws -> Value,
    ) async throws -> Value {
        let directory = Self.temporaryDirectory.appending(component: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue],
            )
        } catch {
            throw FileFailure(file: directory, reason: .filesystem(error as NSError))
        }
        let result = await Result { try await body(directory) }
        let removed: Result<Void, FileFailure> = Result {
            _ = try directory.ifPresent { try FileManager.default.removeItem(at: directory) }
        }
        .mapError { error in FileFailure(file: directory, error) }
        switch (result, removed) {
            case (.success(let value), .success): return value
            case (.success, .failure(let cleanup)): throw cleanup
            case (.failure(let failure), .success): throw failure
            case (.failure(let failure), .failure(let cleanup)): throw AggregateError(first: failure, remaining: [cleanup])
        }
    }

    package func trash() throws(FileFailure) {
        do {
            try unsafe FileManager.default.trashItem(at: self, resultingItemURL: nil)
        } catch {
            throw FileFailure(file: self, reason: .filesystem(error as NSError))
        }
    }
}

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

    package func volumeInfo() throws(Errno) -> VolumeInfo {
        var info = statfs()
        let status: Int32 = unsafe withPlatformString { path in unsafe statfs(path, &info) }
        guard status == 0 else { throw Errno(rawValue: errno) }
        func fixedString<T>(_ tuple: T) -> String {
            withUnsafeBytes(of: tuple) { bytes in
                unsafe bytes.baseAddress.map { pointer in unsafe String(cString: pointer.assumingMemoryBound(to: CChar.self)) } ?? ""
            }
        }
        let blockSize = UInt64(info.f_bsize)
        return VolumeInfo(
            fileSystemType: fixedString(info.f_fstypename),
            mountPoint: FilePath(fixedString(info.f_mntonname)),
            device: fixedString(info.f_mntfromname),
            flags: info.f_flags,
            blockSize: info.f_bsize,
            totalBytes: info.f_blocks * blockSize,
            availableBytes: info.f_bavail * blockSize,
            isReadOnly: info.f_flags & UInt32(MNT_RDONLY) != 0,
            isLocal: info.f_flags & UInt32(MNT_LOCAL) != 0,
        )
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

extension FileDescriptor {
    // --- [OPTIONS]

    package struct CloneOptions: OptionSet, Sendable {
        package static let noOwnerCopy = Self(rawValue: UInt32(CLONE_NOOWNERCOPY))
        package static let acl = Self(rawValue: UInt32(CLONE_ACL))
        package static let noFollowAny = Self(rawValue: UInt32(CLONE_NOFOLLOW_ANY))
        package static let resolveBeneath = Self(rawValue: UInt32(CLONE_RESOLVE_BENEATH))

        package let rawValue: UInt32

        package init(rawValue: UInt32) {
            self.rawValue = rawValue
        }
    }

    package enum Flush: Sendable {
        case full
        case barrier
    }

    // --- [ENTRIES]

    package static func open(
        _ path: FilePath,
        relativeTo directory: FileDescriptor,
        _ mode: AccessMode,
        options: OpenOptions = OpenOptions(),
        permissions: FilePermissions? = nil,
        retryOnInterrupt: Bool = true,
    ) throws(Errno) -> FileDescriptor {
        precondition(permissions != nil || !options.contains(.create), "FileDescriptor.open: 'permissions' must not be nil when 'options' contains '.create'")
        let descriptor: Int32 = unsafe path.withPlatformString { path in
            unsafe openat(directory.rawValue, path, mode.rawValue | options.rawValue, permissions?.rawValue ?? 0)
        }
        switch (descriptor, Errno(rawValue: errno)) {
            case (0..., _): return FileDescriptor(rawValue: descriptor)
            case (_, .interrupted) where retryOnInterrupt: return try open(path, relativeTo: directory, mode, options: options, permissions: permissions)
            case (_, let error): throw error
        }
    }

    package func path() throws(Errno) -> FilePath {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard unsafe fcntl(rawValue, F_GETPATH, &buffer) != -1 else { throw Errno(rawValue: errno) }
        return FilePath(platformString: buffer)
    }

    // --- [TRANSFER]

    package func clone(to destination: FilePath, relativeTo directory: FileDescriptor? = nil, options: CloneOptions = []) throws(Errno) {
        let cloned: Int32 = unsafe destination.withPlatformString { path in
            unsafe fclonefileat(rawValue, directory?.rawValue ?? AT_FDCWD, path, options.rawValue)
        }
        guard cloned == 0 else { throw Errno(rawValue: errno) }
    }
}

extension Collection<FileDescriptor> {
    package func synchronize(_ flush: FileDescriptor.Flush) throws(Errno) {
        let command: Int32 =
            switch flush {
                case .full: F_FULLFSYNC
                case .barrier: F_BARRIERFSYNC
            }
        let devices: [DeviceID] = try map { descriptor throws(Errno) in try descriptor.stat().deviceID }
        let barriers: [DeviceID: FileDescriptor] = Dictionary(zip(devices, self), uniquingKeysWith: { _, last in last })
        let issued = Set(barriers.values)
        for descriptor in self where !issued.contains(descriptor) {
            guard fsync(descriptor.rawValue) == 0 else { throw Errno(rawValue: errno) }
        }
        for descriptor in barriers.values {
            guard fcntl(descriptor.rawValue, command) != -1 else { throw Errno(rawValue: errno) }
        }
    }
}
