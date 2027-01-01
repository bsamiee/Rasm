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

    private static let copyQueue = DispatchQueue(label: "Files.copy", attributes: .concurrent)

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

    fileprivate func isSameFile(as other: FilePath) -> Bool {
        [true, false].contains { following in (try? stat(followTargetSymlink: following)).map { own in own.identity == (try? other.status(followingLinks: following))?.identity } == true }
    }

    fileprivate func isInside(_ folder: Stat.Identity?) -> Bool { folder != nil && ancestors.contains { path in (try? path.status(followingLinks: false))?.identity == folder } }

    fileprivate func resolvesInside(_ folder: Stat.Identity) throws(Errno) -> Bool {
        var crossed = false
        let target = try followingLinks { link in crossed = crossed || link.isInside(folder) }
        return crossed || target.isInside(folder)
    }

    fileprivate func links(into folder: @autoclosure () -> Stat.Identity?) -> Bool {
        switch (try? status(followingLinks: false))?.type {
        case .symbolicLink: folder().flatMap { root in try? resolvesInside(root) } == true
        default: false
        }
    }
}

extension FilePath.CopyOptions {
    fileprivate var followsLinks: Bool { isDisjoint(with: [.noFollowSource, .clone, .cloneForce]) }
    fileprivate var followsDestination: Bool { isDisjoint(with: [.noFollowDestination, .unlink]) }
    fileprivate var copiesData: Bool { isDisjoint(with: [.pack, .unpack]) && !isDisjoint(with: [.data, .dataSparse, .clone, .cloneForce]) }
}

private final class Copying {
    private let source: FilePath
    private let destination: FilePath
    private let options: FilePath.CopyOptions
    private let ignoresAttribute: ((String) -> Bool)?
    private let tree: Stat.Identity?
    private var sources: Set<Stat.Identity>?
    private var progress: CopyProgress?
    private var quit: (from: FilePath, to: FilePath, cause: Errno?)?

    init(from source: FilePath, to destination: FilePath, options: FilePath.CopyOptions, ignoring ignoresAttribute: ((String) -> Bool)?) throws(FileError) {
        (self.source, self.destination, self.options, self.ignoresAttribute) = (source, destination, options, ignoresAttribute)
        let original = try FileError.catching(at: source) { try source.stat(followTargetSymlink: options.followsLinks) }
        let output = try FileError.catching(at: destination) { try destination.status(followingLinks: options.followsDestination) }
        try FileError.require(!source.isSameFile(as: destination), .system(.invalidArgument, at: destination))
        try FileError.require(original.type == .directory || output?.type != .directory, .system(.isDirectory, at: destination))
        switch original.type {
        case .directory where options.contains(.recursive):
            try FileError.require(options.isDisjoint(with: [.pack, .unpack]), .system(.invalidArgument, at: destination))
            let reached = options.followsDestination ? output : try? destination.status()
            let folder = reached?.type == .directory ? reached?.identity : nil
            tree = original.identity
            sources = folder == nil ? nil : []
            let root = try FileError.catching(at: source, source.resolved)
            let overlaps = try FileError.catching(at: destination) { try destination.resolvesInside(original.identity) }
            try FileError.require(!root.isInside(folder) && !overlaps, .system(.invalidArgument, at: destination))
        default: tree = nil
        }
    }

    func run(manager: ProgressManager?, clock: some Clock<Duration>) throws(FileError) {
        let survey = manager == nil && sources == nil ? (bytes: UInt64.zero, files: 0) : try surveyed()
        progress = manager.map { manager in
            let start = clock.now
            return CopyProgress(manager, bytes: survey.bytes, files: survey.files) { start.duration(to: clock.now) }
        }
        try FileError.checkCancellation()
        try transfer()
        progress?.finish()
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
        let output = sources == nil ? nil : try? to.status(followingLinks: follows)
        return from.isSameFile(as: to) || output.flatMap { output in sources?.contains(output.identity) } == true || (follows && to.links(into: tree))
            || (options.followsLinks && from.links(into: (try? destination.status())?.identity))
    }

    private func transfer() throws(FileError) {
        let state = try unsafe FileError.require(copyfile_state_alloc(), or: .system(.noMemory, at: source))
        let callback: copyfile_callback_t = { what, stage, state, from, to, context in
            let incoming = errno
            defer { errno = incoming }
            let copying = unsafe context.map { address in unsafe Unmanaged<Copying>.fromOpaque(address).takeUnretainedValue() }
            return unsafe copying?.receive(what, stage: stage, state: state, from: from, to: to) ?? COPYFILE_QUIT
        }
        let terminator: [CChar] = tree != nil && !source.components.isEmpty ? [CChar(UInt8(ascii: "/")), 0] : [0]
        let name = unsafe source.withPlatformString { path in unsafe Array(chain(UnsafeBufferPointer(start: path, count: source.length), terminator)) }
        try FileError.withCleanup { () throws(FileError) in
            try FileError.catching(at: source) {
                _ = try fileCall { unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) }
                _ = try fileCall { unsafe copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque()) }
            }
            let native = Errno.failure { () throws(Errno) in _ = try fileCall { unsafe destination.withPlatformString { to in unsafe copyfile(name, to, state, options.rawValue) } } }
            let refused = quit.map { quit in FileError.copyFailed(from: quit.from, to: quit.to, cause: quit.cause ?? native ?? .ioError) }
            try (refused ?? native.map { cause in FileError.copyFailed(from: source, to: destination, cause: cause) })?.raise()
        } cleanup: { () throws(FileError) in
            try FileError.catching(at: destination) { _ = try fileCall { unsafe copyfile_state_free(state) } }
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
        case (COPYFILE_COPY_DATA, COPYFILE_PROGRESS): progress?.advance(unsafe copiedBytes(in: state))
        case (COPYFILE_RECURSE_FILE, COPYFILE_FINISH) where progress != nil:
            let cloned = unsafe value(COPYFILE_STATE_WAS_CLONED, of: state, default: false) ? try? entry.from.stat(followTargetSymlink: false).size : nil
            progress?.finishFile(unsafe cloned.map { size in UInt64(clamping: size) } ?? copiedBytes(in: state))
        default: ()
        }
        return COPYFILE_CONTINUE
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
