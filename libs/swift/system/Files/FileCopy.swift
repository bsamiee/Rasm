internal import Algorithms
internal import Concurrency
internal import Darwin
internal import Encoding
public import Foundation
internal import MemberwiseInit
public import System

// --- [TYPES] ---------------------------------------------------------------------------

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

    private static let copyQueue = DispatchConcurrentQueue(label: String(reflecting: Copying.self))

    @concurrent public func move(to destination: FilePath, replacing: Bool = false) async throws(FileError) {
        try await withTaskExecutorPreference(Self.copyQueue) { () async throws(FileError) in
            try FileError.checkCancellation()
            let options: RenameOptions = replacing ? [] : .exclusive
            do throws(Errno) { try rename(to: destination, options: options) } catch .improperLink {
                try Copying(from: self, to: destination, options: [.all, .dataSparse, .noFollow]).moveAcrossVolumes(replacing: replacing)
            } catch { throw .copyFailed(from: self, to: destination, cause: error) }
        }
    }

    @concurrent public func copy(
        to destination: FilePath, options: CopyOptions, ignoringExtendedAttributes filter: (@Sendable (String) -> Bool)? = nil, subprogress: consuming Subprogress? = nil,
        clock: some Clock<Duration> = ContinuousClock()
    ) async throws(FileError) {
        try FileError.require(filter == nil || options.isDisjoint(with: [.clone, .cloneForce]), .system(.invalidArgument, at: self))
        try FileError.checkCancellation()
        let manager = subprogress.take()?.start(totalCount: nil)
        try await withTaskExecutorPreference(Self.copyQueue) { () async throws(FileError) in
            try FileError.checkCancellation()
            try Copying(from: self, to: destination, options: options, ignoring: filter).run(manager: manager, clock: clock)
        }
    }

    fileprivate func isInside(_ folder: Stat.Identity?) -> Bool { folder != nil && ancestors.contains { path in (try? path.status(followingLinks: false))?.identity == folder } }

    fileprivate func resolvesInside(_ folder: Stat.Identity) throws(Errno) -> Bool {
        var crossed = false
        let target = try followingLinks { link in crossed = crossed || link.isInside(folder) }
        return crossed || target.isInside(folder)
    }
}

extension FilePath.CopyOptions {
    fileprivate var followsLinks: Bool { isDisjoint(with: [.noFollowSource, .clone, .cloneForce]) }
    fileprivate var followsDestination: Bool { isDisjoint(with: [.noFollowDestination, .unlink]) }
    fileprivate var copiesData: Bool { isDisjoint(with: [.pack, .unpack, Self(rawValue: copyfile_flags_t(COPYFILE_CHECK))]) && !isDisjoint(with: [.data, .dataSparse, .clone, .cloneForce]) }
}

extension FileDescriptor { fileprivate func linkBytes() throws(Errno) -> [CChar] { try unsafe FilePath.linkBytes { bytes, capacity in unsafe freadlink(rawValue, bytes, capacity) } } }

private final class Copying {
    private struct Item {
        let path: FilePath
        let entry: Stat
        let target: Result<Stat?, Errno>

        init(_ path: FilePath) throws(Errno) {
            self.path = path
            entry = try path.stat(followTargetSymlink: false)
            target = entry.type == .symbolicLink ? Result { () throws(Errno) in try path.status() } : .success(entry)
        }

        var reached: Stat? { try? target.get() }

        func status(following: Bool) throws(Errno) -> Stat? { try following ? target.get() : entry }

        func aliases(_ other: Self) -> Bool { entry.identity == other.entry.identity || reached.map { $0.identity == other.reached?.identity } == true }

        func links(into folder: @autoclosure () -> Stat.Identity?) -> Bool { entry.type == .symbolicLink && folder().flatMap { root in try? path.resolvesInside(root) } == true }
    }

    private enum EntryKind {
        case regular
        case symbolicLink

        init?(_ entry: Stat) {
            switch entry.type {
            case .regular: self = .regular
            case .symbolicLink: self = .symbolicLink
            default: return nil
            }
        }

        var openOption: FileDescriptor.OpenOptions { self == .symbolicLink ? .symlink : .noFollow }
        var flush: FileDescriptor.Flush? { self == .regular ? .barrier : nil }

        func matches(_ written: Stat, original: Stat, comparingLinks: () throws(Errno) -> Bool) throws(Errno) -> Bool {
            switch self {
            case .regular: written.size == original.size
            case .symbolicLink: try comparingLinks()
            }
        }
    }

    private let source: FilePath
    private let destination: FilePath
    private let options: FilePath.CopyOptions
    private let ignoresAttribute: ((String) -> Bool)?
    private var tree: Stat.Identity?
    private var sources: Set<Stat.Identity>?
    private var progress: CopyProgress?
    private var quit: (from: FilePath, to: FilePath, cause: Errno?)?

    init(from source: FilePath, to destination: FilePath, options: FilePath.CopyOptions, ignoring ignoresAttribute: ((String) -> Bool)? = nil) {
        (self.source, self.destination, self.options, self.ignoresAttribute) = (source, destination, options, ignoresAttribute)
    }

    func run(manager: ProgressManager?, clock: some Clock<Duration>) throws(FileError) {
        let moving = options.contains(.move)
        try FileError.require(!moving || options.copiesData, .system(.invalidArgument, at: source))
        let input = try FileError.catching(at: source) { try Item(source) }
        let original = try FileError.catching(at: source) { try Errno.require(input.status(following: options.followsLinks), or: .noSuchFileOrDirectory) }
        let move = try moving ? FileError.require(EntryKind(original), or: .system(.invalidArgument, at: source)) : nil
        let target = try FileError.catching(at: destination) { try FileError.ifPresent { () throws(Errno) in try Item(destination) } }
        let output = try FileError.catching(at: destination) { try target?.status(following: options.followsDestination) }
        try FileError.require(target.map(input.aliases) != true, .system(.invalidArgument, at: destination))
        try FileError.require(original.type == .directory || output?.type != .directory, .system(.isDirectory, at: destination))
        (tree, sources) = try traversal(of: original, into: target)
        let survey = manager == nil && sources == nil ? (bytes: UInt64.zero, files: 0) : try surveyed()
        progress = manager.map { manager in
            let start = clock.now
            return CopyProgress(manager, bytes: survey.bytes, files: survey.files) { start.duration(to: clock.now) }
        }
        try FileError.checkCancellation()
        let remove = try transfer(moving: move.map { ($0, input.entry, original) })
        try remove?()
        progress?.finish()
    }

    private func traversal(of original: Stat, into target: Item?) throws(FileError) -> (Stat.Identity?, Set<Stat.Identity>?) {
        switch original.type {
        case .directory where options.contains(.recursive):
            try FileError.require(options.isDisjoint(with: [.pack, .unpack]), .system(.invalidArgument, at: destination))
            let reached = target?.reached
            let folder = reached?.type == .directory ? reached?.identity : nil
            let root = try FileError.catching(at: source, source.resolved)
            let overlaps = try FileError.catching(at: destination) { try destination.resolvesInside(original.identity) }
            try FileError.require(!root.isInside(folder) && !overlaps, .system(.invalidArgument, at: destination))
            return (original.identity, folder.map { _ in [] })
        default: return (nil, nil)
        }
    }

    private func removeSource(_ entry: Stat, contents: Stat, written: Stat) throws(FileError) {
        do throws(Errno) {
            let current = try destination.stat(followTargetSymlink: options.followsDestination && contents.type != .symbolicLink)
            try Errno.require(current.revision == written.revision && current.type == contents.type, .resourceBusy)
            try Errno.require(contents.type == .symbolicLink || current.size == contents.size, .resourceBusy)
            let target = try contents.identity == entry.identity ? entry : source.stat()
            try Errno.require(target.contentVersion == contents.contentVersion, .resourceBusy)
            try Errno.require(source.stat(followTargetSymlink: false).contentVersion == entry.contentVersion, .resourceBusy)
            try Errno.require(!Task.isCancelled, .canceled)
            try source.unlink()
        } catch { throw .sourceRemovalFailed(from: source, to: destination, cause: error) }
    }

    private func written(from original: Stat, kind: EntryKind, state: copyfile_state_t) throws(Errno) -> Stat {
        let input = unsafe value(COPYFILE_STATE_SRC_FD, of: state, default: CInt(-1))
        let output = unsafe value(COPYFILE_STATE_DST_FD, of: state, default: CInt(-1))
        switch (input, output) {
        case (0..., 0...):
            let (reader, writer) = (FileDescriptor(rawValue: input), FileDescriptor(rawValue: output))
            try Errno.require(reader.stat().contentVersion == original.contentVersion, .resourceBusy)
            let written = try writer.stat()
            try Errno.require(kind.matches(written, original: original) { () throws(Errno) in try reader.linkBytes() == writer.linkBytes() }, .resourceBusy)
            return written
        default: try unsafe Errno.require(value(COPYFILE_STATE_WAS_CLONED, of: state, default: false), .resourceBusy)
        }
        let clone = try destination.stat(followTargetSymlink: false)
        try Errno.require(clone.deviceID == original.deviceID && clone.inode != original.inode && clone.type == original.type, .resourceBusy)
        func stream(_ path: FilePath, _ status: Stat) throws(Errno) -> Int64 {
            let values = try Errno.require(try? path.url.resourceValues(forKeys: [.fileIdentifierKey, .fileContentIdentifierKey]), or: .resourceBusy)
            try Errno.require(values.fileIdentifier == status.inode.rawValue, .resourceBusy)
            return try Errno.require(values.fileContentIdentifier, or: .resourceBusy)
        }
        let identifier = try stream(source, original)
        let delivered = try stream(destination, clone)
        try Errno.require(identifier != 0 && delivered == identifier, .resourceBusy)
        try Errno.require(kind.matches(clone, original: original) { () throws(Errno) in try source.linkBytes() == destination.linkBytes() }, .resourceBusy)
        return clone
    }

    func moveAcrossVolumes(replacing: Bool) throws(FileError) {
        let original = try FileError.catching(at: source) { try source.stat(followTargetSymlink: false) }
        let kind = try FileError.require(EntryKind(original), or: .copyFailed(from: source, to: destination, cause: .improperLink))
        let path = try FileError.catching(at: destination) { try destination.followingLinks(followingLast: false) }
        let folder = path.removingLastComponent()
        let identity = try FileError.catching(at: folder) { try folder.stat(followTargetSymlink: false).identity }
        let existing = try FileError.catching(at: destination) { try destination.status(followingLinks: false)?.contentVersion }
        try FileError.require(replacing || existing == nil, .copyFailed(from: source, to: destination, cause: .fileExists))
        let written = try StagedFile.write(
            to: path, in: identity, committed: { .sourceRemovalFailed(from: source, to: destination, cause: $0) },
            { stage throws(FileError) in
                try FileError.checkCancellation()
                let input = try FileError.catching(at: source) {
                    let flags: FileDescriptor.OpenOptions = [.closeOnExec, .nonBlocking, kind.openOption]
                    return OwnedFileDescriptor(try FileDescriptor.open(source, relativeTo: .workingDirectory, .readOnly, options: flags))
                }
                let file = input.descriptor
                let opened = Result { () throws(FileError) in try open(stage, copying: file, from: original, kind: kind) }
                let output =
                    switch consume opened {
                    case .success(let output): output
                    case .failure(let error): throw error.adding([input.close(at: source)])
                    }
                let target = output.descriptor
                let copied = FileError.failure { () throws(FileError) in _ = try transfer(files: (file, target)) }
                let failure = FileError([copied, input.close(at: source)])
                return try stage.publish(
                    output, after: failure, synchronize: { file throws(Errno) in try kind.flush?.synchronize(file) },
                    { written throws(FileError) in
                        try FileError.checkCancellation()
                        do throws(Errno) {
                            try Errno.require(kind == .symbolicLink || written.size == original.size, .resourceBusy)
                            try Errno.require(source.stat(followTargetSymlink: false).contentVersion == original.contentVersion, .resourceBusy)
                            try Errno.require(destination.followingLinks(followingLast: false) == path, .resourceBusy)
                            try stage.rename(written, replacing: existing)
                        } catch { throw .copyFailed(from: source, to: destination, cause: error) }
                    })
            })
        try written.warning?.raise()
        try removeSource(original, contents: original, written: written.status)
    }

    private func open(_ stage: StagedFile, copying input: FileDescriptor, from original: Stat, kind: EntryKind) throws(FileError) -> OwnedFileDescriptor {
        func refused(_ cause: Errno) -> FileError { .copyFailed(from: source, to: destination, cause: cause) }
        func createLink() throws(Errno) -> Stat {
            let bytes = try input.linkBytes()
            _ = try fileCall { unsafe stage.name.withPlatformString { path in unsafe symlinkat(bytes, stage.directory.rawValue, path) } }
            let entry = try stage.name.stat(relativeTo: stage.directory, flags: .symlinkNoFollow)
            try Errno.require(stage.name.linkBytes(relativeTo: stage.directory) == bytes, .resourceBusy)
            return entry
        }
        let opened = try FileError.catching(input.stat(), as: refused)
        try FileError.require(opened.contentVersion == original.contentVersion, refused(.resourceBusy))
        switch kind {
        case .symbolicLink:
            let entry = try FileError.catching(createLink(), as: refused)
            let flags: FileDescriptor.OpenOptions = [.symlink, .nonBlocking, .closeOnExec]
            let file = try Result { () throws(Errno) in try FileDescriptor.open(stage.name, relativeTo: stage.directory, .readOnly, options: flags) }.mapError { error in
                refused(error).adding([stage.discard(entry)])
            }.get()
            let owner = OwnedFileDescriptor(file)
            do throws(Errno) {
                try Errno.require(file.stat().contentVersion == entry.contentVersion, .resourceBusy)
                return owner
            } catch { throw refused(error).adding([owner.close(at: stage.path), stage.discard(entry)]) }
        case .regular: return try FileError.catching(stage.create(.readWrite), as: refused)
        }
    }

    private func surveyed() throws(FileError) -> (bytes: UInt64, files: Int) {
        var survey = (bytes: UInt64.zero, files: 0)
        try source.forEachEntry(descending: tree != nil, followingRoot: options.followsLinks) { (path: FilePath, status: Stat) throws(FileError) in
            try FileError.checkCancellation()
            let isFollowed = status.type == .symbolicLink && options.followsLinks
            let reached = try isFollowed ? FileError.catching(at: path) { try path.stat() } : status
            let size = options.copiesData && reached.type == .regular ? UInt64(clamping: reached.size) : 0
            survey.bytes += min(size, .max - survey.bytes)
            survey.files += status.type == .directory ? 0 : 1
            sources?.formUnion([status.identity, reached.identity])
        }
        return survey
    }

    private func overlaps(_ from: FilePath, _ to: FilePath, isFolder: Bool) -> Bool {
        let follows = isFolder || options.followsDestination
        let input = try? Item(from)
        let target = try? Item(to)
        let output = follows ? target?.reached : target?.entry
        return target.flatMap { input?.aliases($0) } == true || output.flatMap { sources?.contains($0.identity) } == true || (follows && target?.links(into: tree) == true)
            || (options.followsLinks && input?.links(into: (try? destination.status())?.identity) == true)
    }

    private func transfer(
        moving move: (kind: EntryKind, entry: Stat, contents: Stat)? = nil, files: (input: FileDescriptor, output: FileDescriptor)? = nil
    ) throws(FileError) -> (() throws(FileError) -> Void)? {
        let state = try unsafe FileError.require(copyfile_state_alloc(), or: .system(.noMemory, at: source))
        let callback: copyfile_callback_t = { what, stage, state, from, to, context in
            let incoming = errno
            defer { errno = incoming }
            let copying = unsafe context.map { address in unsafe Unmanaged<Copying>.fromOpaque(address).takeUnretainedValue() }
            return unsafe copying?.receive(what, stage: stage, state: state, from: from, to: to) ?? COPYFILE_QUIT
        }
        return try FileError.withCleanup { () throws(FileError) -> (() throws(FileError) -> Void)? in
            try FileError.catching(at: source) {
                _ = try fileCall { unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) }
                _ = try fileCall { unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque()) }
            }
            let native = Errno.failure { () throws(Errno) in
                _ = try fileCall {
                    switch files {
                    case (let input, let output)?: return unsafe fcopyfile(input.rawValue, output.rawValue, state, options.rawValue)
                    case nil:
                        let copy = move == nil ? options : options.subtracting([.move, .recursive])
                        let flags = move?.kind == .symbolicLink ? copy.union(.exclusive).rawValue : copy.rawValue
                        func copying(_ path: UnsafePointer<CChar>) -> Int32 { unsafe destination.withPlatformString { to in unsafe copyfile(path, to, state, flags) } }
                        return unsafe tree == nil ? source.withPlatformString(copying) : source.withContentsPlatformString(copying)
                    }
                }
            }
            let refused = quit.map { quit in FileError.copyFailed(from: quit.from, to: quit.to, cause: quit.cause ?? native ?? .ioError) }
            try (refused ?? native.map { cause in FileError.copyFailed(from: source, to: destination, cause: cause) })?.raise()
            return try move.map { move throws(FileError) -> () throws(FileError) -> Void in
                do throws(Errno) {
                    let delivered = try unsafe written(from: move.contents, kind: move.kind, state: state)
                    return { [self] () throws(FileError) in try removeSource(move.entry, contents: move.contents, written: delivered) }
                } catch { throw .sourceRemovalFailed(from: source, to: destination, cause: error) }
            }
        } cleanup: { () throws(FileError) in
            do throws(Errno) { _ = try fileCall { unsafe copyfile_state_free(state) } } catch { throw .copyFailed(from: source, to: destination, cause: error) }
        }
    }

    private func receive(_ what: Int32, stage: Int32, state: copyfile_state_t?, from: UnsafePointer<CChar>?, to: UnsafePointer<CChar>?) -> Int32 {
        lazy var entry = unsafe (from: from.map(FilePath.init(platformString:)) ?? source, to: to.map(FilePath.init(platformString:)) ?? destination)
        switch (what, stage) {
        case _ where quit != nil: return COPYFILE_QUIT
        case _ where Task.isCancelled: return refuse(entry, .canceled)
        case (COPYFILE_RECURSE_FILE, COPYFILE_START) where overlaps(entry.from, entry.to, isFolder: false): return refuse(entry, .invalidArgument)
        case (COPYFILE_RECURSE_DIR, COPYFILE_START) where overlaps(entry.from, entry.to, isFolder: true),
            (COPYFILE_RECURSE_DIR_CLEANUP, COPYFILE_START) where overlaps(entry.from, entry.to, isFolder: true):
            return refuse(entry, .invalidArgument)
        case (COPYFILE_COPY_XATTR, COPYFILE_START):
            let isIgnored = unsafe ignoresAttribute(of: state)
            return Task.isCancelled ? refuse(entry, .canceled) : isIgnored ? COPYFILE_SKIP : COPYFILE_CONTINUE
        case (COPYFILE_COPY_XATTR, COPYFILE_ERR) where unsafe !options.contains(.unpack) && ignoresAttribute(of: state): return COPYFILE_CONTINUE
        case (COPYFILE_RECURSE_ERROR, COPYFILE_ERR):
            let record = unsafe value(COPYFILE_STATE_RECURSIVE_SRC_FTSENT, of: state, default: UnsafePointer<FTSENT>?.none)
            return refuse(entry, unsafe record.flatMap { record in unsafe record.pointee.fts_errno == 0 ? nil : Errno(rawValue: record.pointee.fts_errno) })
        case (_, COPYFILE_ERR): return refuse(entry, nil)
        case (COPYFILE_COPY_DATA, COPYFILE_PROGRESS):
            progress?.advance(unsafe copiedBytes(in: state))
            return COPYFILE_CONTINUE
        case (COPYFILE_RECURSE_FILE, COPYFILE_FINISH) where progress != nil:
            let cloned = unsafe value(COPYFILE_STATE_WAS_CLONED, of: state, default: false) ? try? entry.from.stat(followTargetSymlink: false).size : nil
            progress?.finishFile(unsafe cloned.map { size in UInt64(clamping: size) } ?? copiedBytes(in: state))
            return COPYFILE_CONTINUE
        default: return COPYFILE_CONTINUE
        }
    }

    private func refuse(_ entry: (from: FilePath, to: FilePath), _ cause: Errno?) -> Int32 {
        quit = (entry.from, entry.to, cause)
        return COPYFILE_QUIT
    }

    private func value<Value: BitwiseCopyable>(_ key: Int32, of state: copyfile_state_t?, default value: Value) -> Value {
        var value = value
        _ = unsafe copyfile_state_get(state, UInt32(key), &value)
        return value
    }

    private func copiedBytes(in state: copyfile_state_t?) -> UInt64 { UInt64(clamping: unsafe value(COPYFILE_STATE_COPIED, of: state, default: off_t(0))) }

    private func ignoresAttribute(of state: copyfile_state_t?) -> Bool {
        ignoresAttribute.flatMap { ignores in unsafe value(COPYFILE_STATE_XATTRNAME, of: state, default: UnsafePointer<CChar>?.none).map { name in ignores(unsafe String(cString: name)) } } ?? false
    }
}

final class CopyProgress {
    private let manager: ProgressManager
    private let elapsed: () -> Duration
    private let divisor: UInt128
    private let units: Int
    private var finished: UInt64 = 0

    init(_ manager: ProgressManager, bytes: UInt64, files: Int, elapsed: @escaping () -> Duration) {
        let work = max(1, UInt128(bytes) + UInt128(files))
        let divisor = 1 + ((work - 1) >> (Double.significandBitCount + 1))
        (self.manager, self.elapsed, self.divisor, units) = (manager, elapsed, divisor, Int(1 + (work - 1) / divisor))
        (manager.totalByteCount, manager.totalFileCount) = (bytes, files)
        manager.setCounts { [units] completed, total in (completed, total) = (0, units) }
    }

    func finishFile(_ copied: UInt64) {
        manager.completedFileCount = min(manager.completedFileCount + 1, manager.totalFileCount)
        advance(copied)
        finished = manager.completedByteCount
    }

    func finish() {
        (manager.completedByteCount, manager.completedFileCount, manager.estimatedTimeRemaining) = (manager.totalByteCount, manager.totalFileCount, .zero)
        manager.setCounts { [units] completed, _ in completed = units }
    }

    func advance(_ copied: UInt64) {
        let bytes = max(manager.completedByteCount, finished + min(copied, manager.totalByteCount - finished))
        let reached = min(Int((UInt128(bytes) + UInt128(manager.completedFileCount)) / divisor), units - 1)
        let seconds = elapsed() / .seconds(1)
        let rate = seconds > 0 && bytes > 0 ? Double(bytes) / seconds : .nan
        let remaining = Double(manager.totalByteCount - bytes) / rate
        manager.completedByteCount = bytes
        manager.setCounts { completed, _ in completed = reached }
        manager.throughput = UInt64(exactly: rate.rounded(.towardZero)) ?? manager.throughput
        manager.estimatedTimeRemaining = Int64(exactly: remaining.rounded(.towardZero)).map { _ in Duration.seconds(remaining) } ?? manager.estimatedTimeRemaining
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FilePath {
    func withContentsPlatformString<Value>(_ body: (UnsafePointer<CChar>) -> Value) -> Value {
        unsafe withPlatformString { path in
            let bytes = unsafe UnsafeBufferPointer(start: path, count: length)
            return unsafe body(components.isEmpty ? Array(bytes) + [0] : Array(chain(bytes, [CChar(UInt8(ascii: "/")), 0])))
        }
    }
}
