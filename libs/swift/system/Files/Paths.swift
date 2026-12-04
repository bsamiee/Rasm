import CoreServices
package import Encoding
package import Foundation
import SPI.Quarantine
import Synchronization
package import System

// --- [MODELS] --------------------------------------------------------------------------

package enum IOPolicy: Hashable, Sendable {
    package enum Priority: Hashable, Sendable {
        case `default`
        case important
        case passive
        case throttle
        case utility
        case standard

        var value: Int32 {
            switch self {
                case .default: IOPOL_DEFAULT
                case .important: IOPOL_IMPORTANT
                case .passive: IOPOL_PASSIVE
                case .throttle: IOPOL_THROTTLE
                case .utility: IOPOL_UTILITY
                case .standard: IOPOL_STANDARD
            }
        }
    }

    case disk(Priority)
    case updatesAccessTimes(Bool)
    case materializesDatalessFiles(Bool?)
    case resolvesTriggers(Bool)
    case forcesNoDataVolume(Bool)
    case ignoresContentProtection(Bool)

    var codes: (type: Int32, scope: Int32, value: Int32) {
        switch self {
            case .disk(let priority): (IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, priority.value)
            case .updatesAccessTimes(let updates): (IOPOL_TYPE_VFS_ATIME_UPDATES, IOPOL_SCOPE_THREAD, updates ? IOPOL_ATIME_UPDATES_DEFAULT : IOPOL_ATIME_UPDATES_OFF)
            case .materializesDatalessFiles(true?): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_ON)
            case .materializesDatalessFiles(false?): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            case .materializesDatalessFiles(nil): (IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_DEFAULT)
            case .resolvesTriggers(let resolves): (IOPOL_TYPE_VFS_TRIGGER_RESOLVE, IOPOL_SCOPE_PROCESS, resolves ? IOPOL_VFS_TRIGGER_RESOLVE_DEFAULT : IOPOL_VFS_TRIGGER_RESOLVE_OFF)
            case .forcesNoDataVolume(let forces):
                (IOPOL_TYPE_VFS_STATFS_NO_DATA_VOLUME, IOPOL_SCOPE_PROCESS, forces ? IOPOL_VFS_STATFS_FORCE_NO_DATA_VOLUME : IOPOL_VFS_STATFS_NO_DATA_VOLUME_DEFAULT)
            case .ignoresContentProtection(let ignores):
                (IOPOL_TYPE_VFS_CONTENT_PROTECTION, IOPOL_SCOPE_PROCESS, ignores ? IOPOL_VFS_CONTENT_PROTECTION_IGNORE : IOPOL_VFS_CONTENT_PROTECTION_DEFAULT)
        }
    }

    package func apply() throws(Errno) {
        let (type, _, value) = codes
        guard setiopolicy_np(type, IOPOL_SCOPE_PROCESS, value) == 0 else { throw Errno(rawValue: errno) }
    }
}

package struct Quarantine: CustomStringConvertible, Encodable, Hashable, Sendable {
    package enum Kind: CaseIterable, Hashable, RawRepresentable, Sendable {
        case webDownload
        case otherDownload
        case emailAttachment
        case instantMessageAttachment
        case calendarEventAttachment
        case otherAttachment

        package init?(rawValue: String) {
            guard let kind = Self.allCases.first(where: { (kind: Self) -> Bool in kind.rawValue == rawValue }) else { return nil }
            self = kind
        }

        package var rawValue: String {
            let constant: CFString =
                switch self {
                    case .webDownload: kLSQuarantineTypeWebDownload
                    case .otherDownload: kLSQuarantineTypeOtherDownload
                    case .emailAttachment: kLSQuarantineTypeEmailAttachment
                    case .instantMessageAttachment: kLSQuarantineTypeInstantMessageAttachment
                    case .calendarEventAttachment: kLSQuarantineTypeCalendarEventAttachment
                    case .otherAttachment: kLSQuarantineTypeOtherAttachment
                }
            return constant as String
        }
    }

    package let type: Lenient<Kind>?
    package let agentName: String?
    package let timeStamp: Date?

    package var description: String {
        let facts: [String?] = [
            type?.rawValue,
            agentName.map { (agent: String) -> String in "by \(agent)" },
            timeStamp.map { (stamp: Date) -> String in "at \(stamp.formatted(.iso8601))" },
        ]
        return facts.compactMap(\.self).joined(separator: " ")
    }
}

extension Quarantine {
    package init(_ properties: [String: Any]) {
        self.init(
            type: (properties[kLSQuarantineTypeKey as String] as? String).map { (type: String) -> Lenient<Kind> in Lenient(rawValue: type) },
            agentName: properties[kLSQuarantineAgentNameKey as String] as? String,
            timeStamp: properties[kLSQuarantineTimeStampKey as String] as? Date,
        )
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class Copying: Sendable {
    static let queue = DispatchQueue(label: String(reflecting: Copying.self), attributes: .concurrent)

    let source: FilePath
    let destination: FilePath
    let options: FilePath.CopyOptions
    let progress: ProgressManager?
    let cancelled = Atomic<Bool>(false)
    let finished = Atomic<UInt64>(0)
    let failure = Mutex<FileFailure?>(nil)

    init(_ source: FilePath, to destination: FilePath, options: FilePath.CopyOptions, progress: ProgressManager?) {
        (self.source, self.destination, self.options, self.progress) = (source, destination, options, progress)
    }

    var totals: (bytes: UInt64, files: Int) {
        get throws(FileFailure) {
            let root: Stat
            do { root = try source.stat(followTargetSymlink: !options.contains(.noFollowSource)) } catch { throw FileFailure(file: URL(filePath: source.string), reason: .filesystem(error)) }
            guard root.type == .directory, options.contains(.recursive) else { return (root.type == .regular ? UInt64(root.size) : 0, root.type == .directory ? 0 : 1) }
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
            var unread: FileFailure?
            let entries = FileManager.default.enumerator(at: URL(filePath: source.string), includingPropertiesForKeys: Array(keys)) { (entry: URL, error: any Error) -> Bool in
                unread = FileFailure(file: entry, reason: .filesystem(error))
                return false
            }
            let values: [URLResourceValues]
            do {
                values = try (entries?.allObjects ?? []).compactMap { (entry: Any) -> URL? in entry as? URL }.map { (entry: URL) throws -> URLResourceValues in try entry.resourceValues(forKeys: keys)
                }
            } catch {
                throw FileFailure(file: URL(filePath: source.string), reason: .filesystem(error))
            }
            if let unread { throw unread }
            return values.reduce(into: (bytes: UInt64(0), files: 0)) { (totals: inout (bytes: UInt64, files: Int), entry: URLResourceValues) -> Void in
                totals.bytes += entry.isRegularFile == true ? UInt64(entry.fileSize ?? 0) : 0
                totals.files += entry.isDirectory == true ? 0 : 1
            }
        }
    }

    func copy() throws(FileFailure) {
        let expected: (bytes: UInt64, files: Int)? = try progress.map { (progress: ProgressManager) throws(FileFailure) -> (bytes: UInt64, files: Int) in
            let measured = try totals
            progress.totalByteCount = measured.bytes
            progress.totalFileCount = measured.files
            progress.setCounts { (_: inout Int, total: inout Int?) -> Void in total = measured.bytes == 0 ? nil : Int(measured.bytes) }
            return measured
        }
        guard let state = unsafe copyfile_state_alloc() else { throw FileFailure(file: URL(filePath: source.string), reason: .filesystem(Errno(rawValue: errno))) }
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
                    let quarantine: Bool = unsafe attribute.map { (name: UnsafePointer<CChar>) -> Bool in unsafe strcmp(name, qtn_xattr_name) == 0 } == true
                    switch (copying.cancelled.load(ordering: .relaxed), what, stage) {
                        case (true, _, _): return COPYFILE_QUIT
                        case (false, COPYFILE_COPY_XATTR, COPYFILE_ERR) where quarantine && !copying.options.contains(.unpack): return COPYFILE_CONTINUE
                        case (false, _, COPYFILE_ERR):
                            let failed = FileFailure(
                                file: URL(filePath: unsafe from.map { (path: UnsafePointer<CChar>) -> String in unsafe String(cString: path) } ?? copying.source.string),
                                reason: .uncopied(to: unsafe to.map { (path: UnsafePointer<CChar>) -> FilePath in unsafe FilePath(platformString: path) } ?? copying.destination, cause: error),
                            )
                            copying.failure.withLock { (failure: inout FileFailure?) -> Void in failure = failure ?? failed }
                            return COPYFILE_QUIT
                        case (false, COPYFILE_COPY_DATA, COPYFILE_PROGRESS):
                            let bytes: UInt64 = copying.finished.load(ordering: .relaxed) + UInt64(copied)
                            copying.progress?.completedByteCount = bytes
                            copying.progress?.setCounts { (completed: inout Int, _: inout Int?) -> Void in completed = Int(bytes) }
                            return COPYFILE_CONTINUE
                        case (false, COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
                            let bytes: UInt64 = copying.finished.add(UInt64(copied), ordering: .relaxed).newValue
                            copying.progress?.completedByteCount = bytes
                            copying.progress?.completedFileCount += 1
                            copying.progress?.setCounts { (completed: inout Int, _: inout Int?) -> Void in completed = Int(bytes) }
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
                unsafe source.withPlatformString { (from: UnsafePointer<CChar>) -> Int32 in
                    unsafe destination.withPlatformString { (to: UnsafePointer<CChar>) -> Int32 in unsafe copyfile(from, to, state, options.rawValue) }
                }
            } else {
                -1
            }
        let error = Errno(rawValue: errno)
        let freed: Int32 = unsafe copyfile_state_free(state)
        let closing = FileFailure(file: URL(filePath: destination.string), reason: .filesystem(Errno(rawValue: errno)))
        let recorded: FileFailure? = failure.withLock { (recorded: inout FileFailure?) -> FileFailure? in recorded }
        let failed: FileFailure? =
            switch (copied, cancelled.load(ordering: .relaxed), recorded) {
                case (0..., _, _): nil
                case (_, true, _): FileFailure(file: URL(filePath: source.string), reason: .cancelled)
                case (_, false, let recorded?): recorded
                case (_, false, nil): FileFailure(file: URL(filePath: source.string), reason: .uncopied(to: destination, cause: error))
            }
        switch (failed, freed) {
            case (nil, 0):
                guard let progress, let expected else { return }
                progress.completedByteCount = expected.bytes
                progress.completedFileCount = expected.files
                progress.setCounts { (completed: inout Int, total: inout Int?) -> Void in completed = total ?? completed }
            case (let failed?, 0): throw failed
            case (nil, _): throw closing
            case (let failed?, _): throw FileFailure(file: URL(filePath: source.string), reason: .filesystem(AggregateError(first: failed, remaining: [closing])))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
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

    package init(inode: Inode, fileSystemOf path: FilePath) throws(Errno) {
        var fileSystem = statfs()
        let stated: Int32 = unsafe path.withPlatformString { (path: UnsafePointer<CChar>) -> Int32 in unsafe statfs(path, &fileSystem) }
        guard stated == 0 else { throw Errno(rawValue: errno) }
        let size = Int(MAXPATHLEN)
        var buffer = [CChar](repeating: 0, count: size)
        guard unsafe fsgetpath(&buffer, size, &fileSystem.f_fsid, inode.rawValue) != -1 else { throw Errno(rawValue: errno) }
        self.init(platformString: buffer)
    }

    // --- [TRANSFER]

    package func rename(
        to destination: FilePath,
        relativeTo directory: FileDescriptor? = nil,
        destinationRelativeTo destinationDirectory: FileDescriptor? = nil,
        options: RenameOptions = [],
    ) throws(Errno) {
        let renamed: Int32 = unsafe withPlatformString { (source: UnsafePointer<CChar>) -> Int32 in
            unsafe destination.withPlatformString { (target: UnsafePointer<CChar>) -> Int32 in
                unsafe renameatx_np(directory?.rawValue ?? AT_FDCWD, source, (destinationDirectory ?? directory)?.rawValue ?? AT_FDCWD, target, options.rawValue)
            }
        }
        guard renamed == 0 else { throw Errno(rawValue: errno) }
    }

    @concurrent
    package func copy(to destination: FilePath, options: CopyOptions, subprogress: consuming Subprogress? = nil) async throws(FileFailure) {
        let progress: ProgressManager? =
            switch consume subprogress {
                case .some(let subprogress): subprogress.start(totalCount: nil)
                case .none: nil
            }
        let copying = Copying(self, to: destination, options: options, progress: progress)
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

    package struct ExtendedAttributeOptions: OptionSet, Sendable {
        package static let create = Self(rawValue: XATTR_CREATE)
        package static let replace = Self(rawValue: XATTR_REPLACE)
        package static let showCompression = Self(rawValue: XATTR_SHOWCOMPRESSION)

        package let rawValue: Int32

        package init(rawValue: Int32) {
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
        let descriptor: Int32 = unsafe path.withPlatformString { (path: UnsafePointer<CChar>) -> Int32 in
            unsafe openat(directory.rawValue, path, mode.rawValue | options.rawValue, permissions?.rawValue ?? 0)
        }
        switch (descriptor, Errno(rawValue: errno)) {
            case (0..., _): return FileDescriptor(rawValue: descriptor)
            case (_, .interrupted) where retryOnInterrupt: return try open(path, relativeTo: directory, mode, options: options, permissions: permissions)
            case (_, let error): throw error
        }
    }

    // --- [TRANSFER]

    package func clone(to destination: FilePath, relativeTo directory: FileDescriptor? = nil, options: CloneOptions = []) throws(Errno) {
        let cloned: Int32 = unsafe destination.withPlatformString { (path: UnsafePointer<CChar>) -> Int32 in
            unsafe fclonefileat(rawValue, directory?.rawValue ?? AT_FDCWD, path, options.rawValue)
        }
        guard cloned == 0 else { throw Errno(rawValue: errno) }
    }

    // --- [EXTENDED_ATTRIBUTES]

    package func extendedAttribute(_ name: String, options: ExtendedAttributeOptions = []) throws(Errno) -> Data? {
        do throws(Errno) {
            return try unsafe Self.sized { (buffer: UnsafeMutableRawBufferPointer) -> Int in unsafe fgetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) }
        } catch  where error == .attributeNotFound {
            return nil
        }
    }

    package func extendedAttributeNames(options: ExtendedAttributeOptions = []) throws(Errno) -> [String] {
        let names: Data = try unsafe Self.sized { (buffer: UnsafeMutableRawBufferPointer) -> Int in
            unsafe flistxattr(rawValue, buffer.baseAddress?.assumingMemoryBound(to: CChar.self), buffer.count, options.rawValue)
        }
        return names.split(separator: 0).map { (name: Data) -> String in String(decoding: name, as: UTF8.self) }
    }

    package func setExtendedAttribute(_ name: String, to value: Data?, options: ExtendedAttributeOptions = []) throws(Errno) {
        let status: Int32 =
            switch value {
                case let value?:
                    unsafe value.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Int32 in unsafe fsetxattr(rawValue, name, buffer.baseAddress, buffer.count, 0, options.rawValue) }
                case nil: unsafe fremovexattr(rawValue, name, options.rawValue)
            }
        guard status == -1 else { return }
        let error = Errno(rawValue: errno)
        guard value == nil, error == .attributeNotFound else { throw error }
    }

    private static func sized(_ read: (UnsafeMutableRawBufferPointer) -> Int) throws(Errno) -> Data {
        let size: Int = unsafe read(UnsafeMutableRawBufferPointer(start: nil, count: 0))
        guard size != -1 else { throw Errno(rawValue: errno) }
        var value = Data(count: size)
        let filled: Int = unsafe value.withUnsafeMutableBytes(read)
        switch (filled, Errno(rawValue: errno)) {
            case (0..., _): return value.prefix(filled)
            case (_, .outOfRange): return try unsafe sized(read)
            case (_, let error): throw error
        }
    }
}

extension Collection<FileDescriptor> {
    package func synchronize(_ flush: FileDescriptor.Flush) throws(Errno) {
        let command: Int32 =
            switch flush {
                case .full: F_FULLFSYNC
                case .barrier: F_BARRIERFSYNC
            }
        let devices: [DeviceID] = try map { (descriptor: FileDescriptor) throws(Errno) -> DeviceID in try descriptor.stat().deviceID }
        let barriers: [DeviceID: FileDescriptor] = Dictionary(zip(devices, self), uniquingKeysWith: { (_: FileDescriptor, last: FileDescriptor) -> FileDescriptor in last })
        let issued = Set(barriers.values)
        for descriptor in self where !issued.contains(descriptor) {
            guard fsync(descriptor.rawValue) == 0 else { throw Errno(rawValue: errno) }
        }
        for descriptor in barriers.values {
            guard fcntl(descriptor.rawValue, command) != -1 else { throw Errno(rawValue: errno) }
        }
    }
}

package func withIOPolicy<Value, Failure: Error>(_ policy: IOPolicy, _ body: () throws(Failure) -> Value) throws(Errno) -> (value: Result<Value, Failure>, restored: Errno?) {
    let (type, scope, value) = policy.codes
    let previous: Int32 = getiopolicy_np(type, scope)
    guard previous != -1 else { throw Errno(rawValue: errno) }
    if case .disk(let priority) = policy, priority != .default, priority != .passive, qos_class_self() != QOS_CLASS_UNSPECIFIED { throw .invalidArgument }
    guard setiopolicy_np(type, scope, value) == 0 else { throw Errno(rawValue: errno) }
    let outcome: Result<Value, Failure> = Result(catching: body)
    return (outcome, setiopolicy_np(type, scope, previous) == 0 ? nil : Errno(rawValue: errno))
}
