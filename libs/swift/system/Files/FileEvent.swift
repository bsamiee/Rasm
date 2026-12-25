internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import CoreServices.FSEvents
internal import Darwin
public import Dispatch
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

public struct FileEvent: Equatable, Sendable {
    public enum SelfEvents: Codable, Hashable, Sendable {
        case include
        case ignore
    }

    @MemberwiseInit(.public) public struct Flags: OptionSet, Hashable, Sendable {
        public let rawValue: FSEventStreamEventFlags

        public static let mustScanSubDirs = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        public static let userDropped = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped))
        public static let kernelDropped = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped))
        public static let eventIdsWrapped = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped))
        public static let historyDone = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone))
        public static let rootChanged = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged))
        public static let mount = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagMount))
        public static let unmount = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagUnmount))
        public static let itemCreated = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated))
        public static let itemRemoved = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved))
        public static let itemInodeMetaMod = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod))
        public static let itemRenamed = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed))
        public static let itemModified = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified))
        public static let itemFinderInfoMod = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemFinderInfoMod))
        public static let itemChangeOwner = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemChangeOwner))
        public static let itemXattrMod = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemXattrMod))
        public static let itemIsFile = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile))
        public static let itemIsDir = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir))
        public static let itemIsSymlink = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsSymlink))
        public static let ownEvent = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagOwnEvent))
        public static let itemIsHardlink = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsHardlink))
        public static let itemIsLastHardlink = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsLastHardlink))
        public static let itemCloned = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCloned))
    }

    public struct History: Codable, Hashable, Sendable {
        fileprivate enum Scope: Codable, Hashable, Sendable {
            case host([FilePath: UUID])
            case volume(root: FilePath, database: UUID, identifier: UUID?)
        }

        public let id: FSEventStreamEventId
        fileprivate let scope: Scope
        fileprivate let exclusions: Set<FilePath>
        fileprivate let selfEvents: SelfEvents

        public var databases: Set<UUID> {
            switch scope {
            case .host(let roots): Set(roots.values)
            case .volume(_, let database, _): [database]
            }
        }

        public var roots: Set<FilePath> {
            switch scope {
            case .host(let roots): Set(roots.keys)
            case .volume(let root, _, _): [root]
            }
        }

        fileprivate func advanced(to latest: FSEventStreamEventId?) -> Self? {
            let id = max(id, latest ?? 0)
            return id.isCursor ? Self(id: id, scope: scope, exclusions: exclusions, selfEvents: selfEvents) : nil
        }
    }

    public struct Batch: Sendable {
        public let events: [FileEvent]
        public let needsRescan: Bool
        public let history: History?
    }

    public struct Watcher: AsyncSequence, Sendable {
        public struct AsyncIterator: AsyncIteratorProtocol {
            private var deliveries: ThrowingStream<Stream.Delivery, FileError>.AsyncIterator?
            private var nextOrdinal: UInt64 = 0
            private var historyIsComplete = true

            fileprivate init(deliveries: ThrowingStream<Stream.Delivery, FileError>.AsyncIterator?) { self.deliveries = deliveries }

            public mutating func next() async throws(FileError) -> Batch? { try await next(isolation: #isolation) }

            public mutating func next(isolation actor: isolated (any Actor)?) async throws(FileError) -> Batch? {
                try await deliveries?.next(isolation: actor).map { delivery in
                    let (batch, isComplete) = (delivery.batch, nextOrdinal == delivery.ordinal)
                    historyIsComplete = historyIsComplete && isComplete
                    nextOrdinal = delivery.ordinal &+ 1
                    return Batch(
                        events: (isComplete ? [] : delivery.roots.map { root in FileEvent.rescan(root, because: .userDropped) }) + batch.events, needsRescan: batch.needsRescan || !isComplete,
                        history: historyIsComplete ? batch.history : nil)
                }
            }
        }

        fileprivate let deliveries: ThrowingStream<Stream.Delivery, FileError>
        fileprivate let stream: Stream

        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(deliveries: stream.claimed.exchange(true, ordering: .relaxed) ? nil : deliveries.makeAsyncIterator()) }

        public func flush() async { await stream.flush() }

        public func cancel() { stream.enqueue { stream in stream.stop() } }
    }

    private struct FileStamp: Equatable {
        let identity: Stat.Identity
        let size: Int64
        let modified: Duration

        init(_ stat: Stat) { (identity, size, modified) = (stat.identity, stat.size, Duration(stat.st_mtim)) }
    }

    @safe fileprivate actor Stream {
        struct Delivery: Sendable {
            let ordinal: UInt64
            let batch: Batch
            let roots: [FilePath]
        }

        enum Target: Sendable {
            case host([URL], excluding: [URL])
            case volume(FilePath, mountedAt: URL, excluding: [FilePath])
        }

        struct Watch {
            let paths: [FilePath]
            let exclusions: [FilePath]
            let volume: (mount: FilePath, device: dev_t, inode: Inode, database: UUID?, identifier: UUID?)?
            let scope: History.Scope?

            init(_ target: Target) throws(FileError) {
                switch target {
                case .host(let files, excluding: let excluded):
                    paths = try files.map(Self.absolutePath)
                    exclusions = try excluded.map(Self.absolutePath)
                    volume = nil
                    let bindings = Set(paths).map { path -> (FilePath, UUID?) in
                        let ancestors = sequence(first: path) { path in
                            let parent = path.removingLastComponent()
                            return parent == path ? nil : parent
                        }
                        let device = ancestors.lazy.map { ancestor in Result { () throws(Errno) in try ancestor.stat(followTargetSymlink: false).deviceID.rawValue } }.first { result in
                            switch result {
                            case .failure(.noSuchFileOrDirectory): false
                            default: true
                            }
                        }?[case: \.success]
                        return (path, device.flatMap(FSEventsCopyUUIDForDevice).map(UUID.init(_:)))
                    }
                    scope = bindings.contains { $0.1 == nil } ? nil : .host(Dictionary(uniqueKeysWithValues: bindings.compactMap { path, database in database.map { (path, $0) } }))
                case .volume(let path, mountedAt: let mountURL, excluding: let excluded):
                    let mount = try mountURL.canonical().filePath
                    paths = [try Self.relativePath(path)]
                    exclusions = try excluded.map(Self.relativePath)
                    let (root, metadata) = try FileError.catching(at: mount) {
                        (try mount.url.resourceValues(forKeys: [.isVolumeKey, .volumeUUIDStringKey]), try mount.stat(followTargetSymlink: false))
                    }
                    let identifier = root.volumeUUIDString.flatMap(UUID.init(uuidString:))
                    switch root.isVolume == true ? metadata.deviceID.rawValue : 0 {
                    case 0: throw .watchFailed([mount])
                    case let device:
                        let database = FSEventsCopyUUIDForDevice(device).map(UUID.init(_:))
                        volume = (mount, device, metadata.inode, database, identifier)
                        scope = database.map { .volume(root: path, database: $0, identifier: identifier) }
                    }
                }
            }

            private static func absolutePath(_ url: URL) throws(FileError) -> FilePath {
                switch FilePath(url) {
                case let path? where path.isAbsolute && FilePath(path.string) == path: path
                default: throw .invalidPath(url)
                }
            }

            private static func relativePath(_ path: FilePath) throws(FileError) -> FilePath {
                switch path.components.first?.kind {
                case .parentDirectory: throw .system(.invalidArgument, at: path)
                case _ where path.isRelative && path.isLexicallyNormal && FilePath(path.string) == path: path
                default: throw .system(.invalidArgument, at: path)
                }
            }

            var roots: [FilePath] { volume.map { [$0.mount.appending((paths.first ?? FilePath()).components)] } ?? paths }

            var isMounted: Bool {
                switch volume {
                case nil: true
                case let volume?:
                    switch Result(catching: { () throws(Errno) in try volume.mount.stat(followTargetSymlink: false) }) {
                    case .success(let metadata) where metadata.deviceID.rawValue == volume.device && metadata.inode == volume.inode:
                        (volume.database.map { FSEventsCopyUUIDForDevice(volume.device).map(UUID.init(_:)) == $0 } ?? true)
                            && (volume.identifier.map { expected in
                                switch Result(catching: { try volume.mount.url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString.flatMap { UUID(uuidString: $0) } }) {
                                case .success(let identifier): identifier == expected
                                case .failure: false
                                }
                            } ?? true)
                    default: false
                    }
                }
            }
        }

        @safe final class Handle: Sendable {
            private let stream: Mutex<FSEventStreamRef>

            init(watching watch: Watch, since: FSEventStreamEventId?, selfEvents: SelfEvents, latency: Duration, for owner: Stream) throws(FileError) {
                let extended: Int = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateWithDocID
                let watched: Int = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagMarkSelf | kFSEventStreamCreateFlagNoDefer
                let chosen: Int = (selfEvents == .ignore ? kFSEventStreamCreateFlagIgnoreSelf : 0) | (since == nil ? 0 : kFSEventStreamCreateFlagFullHistory)
                var context = unsafe FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(owner).toOpaque(), retain: nil, release: nil, copyDescription: nil)
                let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, eventIds in
                    switch unsafe info {
                    case let info?:
                        let owner: Stream = unsafe Unmanaged<Stream>.fromOpaque(info).takeUnretainedValue()
                        let entries = unsafe Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue().map { entry in Fields(entry as? NSDictionary) }
                        let flags = unsafe UnsafeBufferPointer(start: eventFlags, count: count).map(Flags.init(rawValue:))
                        let ids = unsafe Array(UnsafeBufferPointer(start: eventIds, count: count))
                        owner.assumeIsolated { owner in owner.publish(entries, flags: flags, ids: ids) }
                    case nil: ()
                    }
                }
                let paths = watch.paths.map(\.string) as CFArray
                let cursor = since ?? .sinceNow
                let interval = latency / .seconds(1)
                let options = FSEventStreamCreateFlags(extended | watched | chosen)
                let created: FSEventStreamRef? =
                    switch watch.volume {
                    case nil: unsafe FSEventStreamCreate(nil, callback, &context, paths, cursor, interval, options)
                    case let volume?: unsafe FSEventStreamCreateRelativeToDevice(nil, callback, &context, volume.device, paths, cursor, interval, options)
                    }
                let watchFailure = FileError.watchFailed(watch.roots)
                switch unsafe created {
                case nil: throw watchFailure
                case let created?:
                    unsafe FSEventStreamSetDispatchQueue(created, owner.queue)
                    let excluded = watch.exclusions.isEmpty || (unsafe FSEventStreamSetExclusionPaths(created, watch.exclusions.map(\.string) as CFArray))
                    let failure: FileError? = excluded ? ((unsafe FSEventStreamStart(created)) ? nil : watchFailure) : .exclusionFailed(watch.exclusions)
                    switch failure {
                    case nil: unsafe stream = Mutex(created)
                    case let failure?:
                        unsafe FSEventStreamInvalidate(created)
                        unsafe FSEventStreamRelease(created)
                        throw failure
                    }
                }
            }

            deinit {
                unsafe stream.withLock { stream in
                    unsafe FSEventStreamStop(stream)
                    unsafe FSEventStreamInvalidate(stream)
                    unsafe FSEventStreamRelease(stream)
                }
            }

            @concurrent func flush() async { await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) { unsafe stream.withLock { stream in unsafe FSEventStreamFlushSync(stream) } } }
        }

        let continuation: ThrowingStream<Delivery, FileError>.Continuation
        let queue = DispatchSerialQueue(label: String(reflecting: FileEvent.self))
        nonisolated let claimed = Atomic(false)
        private var watch: Watch?
        private var history: History?
        private var handle: Handle?
        private var ordinal: UInt64 = 0

        init(continuation: ThrowingStream<Delivery, FileError>.Continuation) { self.continuation = continuation }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        nonisolated func enqueue(_ work: @escaping @Sendable (isolated Stream) -> Void) { queue.async { [self] in assumeIsolated(work) } }

        func start(_ target: Target, since previous: History?, selfEvents: SelfEvents, latency: Duration) {
            do throws(FileError) {
                let watch = try Watch(target)
                self.watch = watch
                switch watch.paths.first {
                case nil: stop()
                case let path? where latency < .zero: throw .system(.invalidArgument, at: watch.roots.first ?? path)
                case .some:
                    let current: FSEventStreamEventId =
                        switch (watch.scope, watch.volume) {
                        case (nil, _): 0
                        case (.some, nil): FSEventsGetCurrentEventId()
                        case (.some, let volume?): FSEventsGetLastEventIdForDeviceBeforeTime(volume.device, Date.now.timeIntervalSince1970)
                        }
                    let exclusions = Set(watch.exclusions)
                    let resumed = previous.flatMap { history in
                        history.id.isCursor && history.id <= current && history.scope == watch.scope && history.exclusions == exclusions && history.selfEvents == selfEvents ? history : nil
                    }
                    let initial = watch.scope.map { scope in History(id: current == .sinceNow ? 0 : current, scope: scope, exclusions: exclusions, selfEvents: selfEvents) }
                    let start = resumed ?? initial?.advanced(to: nil)
                    history = resumed ?? initial
                    handle = try Handle(watching: watch, since: start?.id, selfEvents: selfEvents, latency: latency, for: self)
                    switch watch.volume {
                    case .some where !watch.isMounted: throw .watchFailed(watch.roots)
                    case nil, .some: deliver(Batch(events: [], needsRescan: resumed == nil, history: start))
                    }
                }
            } catch { stop(throwing: error) }
        }

        private func publish(_ entries: [Fields], flags: [Flags], ids: [FSEventStreamEventId]) {
            switch watch {
            case nil: ()
            case let watch?:
                let (mount, root) = (watch.volume?.mount, watch.paths.first ?? FilePath("/"))
                let events = zip(entries, zip(flags, ids)).compactMap { fields, event in FileEvent(fields, flags: event.0, id: event.1, mount: mount, root: root) }
                let seen = flags.reduce(into: Flags()) { seen, flags in seen.formUnion(flags) }
                let isMounted = seen.isDisjoint(with: [.mount, .unmount, .rootChanged]) || watch.isMounted
                let isMoved = mount != nil && events.contains { event in !event.flags.isDisjoint(with: [.itemRenamed, .itemRemoved, .itemCreated]) && watch.roots.contains(event.path) }
                let lost = seen.intersection([.userDropped, .kernelDropped, .eventIdsWrapped]).union(events.count == flags.count ? [] : .userDropped).union(isMounted && !isMoved ? [] : .rootChanged)
                let delivered = (lost.isEmpty ? [] : watch.roots.map { root in FileEvent.rescan(root, because: lost) }) + events
                let needsRescan = delivered.contains { event in event.mustScanSubDirs }
                let latest = events.lazy.filter { event in !event.flags.contains(.historyDone) && event.id != .sinceNow }.map(\.id).max()
                history = lost.isEmpty && seen.isDisjoint(with: [.rootChanged, .mount, .unmount]) ? history : nil
                let checkpoint = needsRescan ? nil : history?.advanced(to: latest)
                history = checkpoint ?? history
                deliver(Batch(events: delivered, needsRescan: needsRescan, history: checkpoint))
                switch watch.volume {
                case .some where !isMounted: enqueue { stream in stream.stop() }
                case nil, .some: ()
                }
            }
        }

        private func deliver(_ batch: Batch) {
            continuation.yield(Delivery(ordinal: ordinal, batch: batch, roots: watch?.roots ?? []))
            ordinal &+= 1
        }

        func flush() async { await handle?.flush() }

        func stop(throwing failure: FileError? = nil) {
            continuation.finish(throwing: failure)
            handle = nil
        }
    }

    struct Fields: Sendable {
        let path: FilePath?
        let inode: Inode?
        let documentIdentifier: Int?

        init(_ entry: NSDictionary?) {
            path = (entry?[kFSEventStreamEventExtendedDataPathKey] as? String).map { path in FilePath(path) }
            inode = (entry?[kFSEventStreamEventExtendedFileIDKey] as? UInt64).map(Inode.init(_:))
            documentIdentifier = entry?[kFSEventStreamEventExtendedDocIDKey] as? Int
        }
    }

    public let path: FilePath
    public let flags: Flags
    public let id: FSEventStreamEventId
    public let inode: Inode?
    public let documentIdentifier: Int?

    init(path: FilePath, flags: Flags, id: FSEventStreamEventId, inode: Inode? = nil, documentIdentifier: Int? = nil) {
        (self.path, self.flags, self.id, self.inode, self.documentIdentifier) = (path, flags, id, inode, documentIdentifier)
    }

    init?(_ fields: Fields, flags: Flags, id: FSEventStreamEventId, mount: FilePath? = nil, root: FilePath = FilePath("/")) {
        let path: FilePath? =
            switch (flags.contains(.historyDone), mount, fields.path) {
            case (true, let mount?, _): mount.appending(root.components)
            case (true, nil, _): root
            case (false, let mount?, let stated?): mount.lexicallyResolving(stated)
            case (false, nil, let stated?) where stated.isAbsolute: stated
            default: nil
            }
        switch path {
        case nil: return nil
        case let path?: self.init(path: path, flags: flags, id: id, inode: fields.inode, documentIdentifier: fields.documentIdentifier)
        }
    }

    private static func rescan(_ path: FilePath, because cause: Flags) -> Self { Self(path: path, flags: cause.union(.mustScanSubDirs), id: 0) }

    public var url: URL { unsafe path.withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: flags.contains(.itemIsDir), relativeTo: nil) } }

    public var mustScanSubDirs: Bool { !flags.isDisjoint(with: [.mustScanSubDirs, .rootChanged, .userDropped, .kernelDropped, .eventIdsWrapped, .mount, .unmount]) }

    // --- [OBSERVATION]

    public static func events(
        of files: [URL], since history: History? = nil, excluding exclusions: [URL] = [], selfEvents: SelfEvents = .include, latency: Duration = .zero, pendingBatches: Int = 32
    ) -> Watcher { events(.host(files, excluding: exclusions), since: history, selfEvents: selfEvents, latency: latency, pendingBatches: pendingBatches) }

    public static func events(
        onVolumeMountedAt volume: URL, at path: FilePath = FilePath(), since history: History? = nil, excluding exclusions: [FilePath] = [], selfEvents: SelfEvents = .include,
        latency: Duration = .zero, pendingBatches: Int = 32
    ) -> Watcher { events(.volume(path, mountedAt: volume, excluding: exclusions), since: history, selfEvents: selfEvents, latency: latency, pendingBatches: pendingBatches) }

    private static func events(_ target: Stream.Target, since history: History?, selfEvents: SelfEvents, latency: Duration, pendingBatches: Int) -> Watcher {
        let (deliveries, continuation) = ThrowingStream<Stream.Delivery, FileError>.makeStream(bufferingPolicy: .bufferingNewest(max(1, pendingBatches)))
        let stream = Stream(continuation: continuation)
        continuation.onTermination = { _ in stream.enqueue { stream in stream.stop() } }
        stream.enqueue { stream in stream.start(target, since: history, selfEvents: selfEvents, latency: latency) }
        return Watcher(deliveries: deliveries, stream: stream)
    }

    public static func values<Value: Equatable & Sendable, Failure: Error>(
        of files: [URL], selfEvents: SelfEvents = .include, latency: Duration = .zero, _ read: @escaping @Sendable () async throws(Failure) -> Value
    ) -> some AsyncSequence<Result<Value, Failure>, FileError> & Sendable {
        events(of: files, selfEvents: selfEvents, latency: latency).map { @concurrent _ in await Result(catching: read) }.removeDuplicates { previous, next in
            switch (previous, next) {
            case (.success(let previous), .success(let next)): previous == next
            case (.success, .failure), (.failure, _): false
            }
        }
    }

    // --- [MODIFICATIONS]

    public static func written<Value, Failure: Error>(_ files: [URL], during work: () async throws(Failure) -> Value) async throws(Failure) -> (value: Value, written: Result<[URL], FileError>) {
        let before = Result { () throws(FileError) in try files.map(modifications(of:)) }
        let value = try await work()
        let written = before.flatMap { before in Result { () throws(FileError) in try diffModifications(before: before, after: files.map(modifications(of:)), files: files) } }
        return (value, written)
    }

    private static func modifications(of document: URL) throws(FileError) -> [FilePath: FileStamp] {
        var document = document
        document.removeAllCachedResourceValues()
        let path = document.filePath
        return try FileError.ifPresent(document) { () throws(any Error) in
            let isPackage = try document.resourceValues(forKeys: [.isPackageKey]).isPackage == true
            let entries = try isPackage ? FileManager.default.subpathsOfDirectory(atPath: path.string).map { entry in path.appending(entry) } : []
            return try Dictionary(uniqueKeysWithValues: ([path] + entries).map { entry in (entry, FileStamp(try entry.stat(followTargetSymlink: false))) })
        } ?? [:]
    }

    static func diffModifications<Snapshot: Equatable>(before: [Snapshot], after: [Snapshot], files: [URL]) -> [URL] {
        zip(files, zip(before, after)).compactMap { file, snapshots in snapshots.0 == snapshots.1 ? nil : file }
    }
}

@available(*, unavailable) extension FileEvent.Watcher.AsyncIterator: Sendable {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FileDescriptor {
    @MemberwiseInit(.public) public struct Changes: OptionSet, Hashable, Sendable {
        public let rawValue: DispatchSource.FileSystemEvent.RawValue

        public static let deleted = Self(rawValue: DispatchSource.FileSystemEvent.delete.rawValue)
        public static let written = Self(rawValue: DispatchSource.FileSystemEvent.write.rawValue)
        public static let extended = Self(rawValue: DispatchSource.FileSystemEvent.extend.rawValue)
        public static let attributes = Self(rawValue: DispatchSource.FileSystemEvent.attrib.rawValue)
        public static let linked = Self(rawValue: DispatchSource.FileSystemEvent.link.rawValue)
        public static let renamed = Self(rawValue: DispatchSource.FileSystemEvent.rename.rawValue)
        public static let revoked = Self(rawValue: DispatchSource.FileSystemEvent.revoke.rawValue)
        public static let unlocked = Self(rawValue: DispatchSource.FileSystemEvent.funlock.rawValue)
    }

    public func changes(_ watched: Changes) throws(Errno) -> AsyncStream<Changes> { try watch(watched).changes }

    func watch(_ watched: Changes) throws(Errno) -> (changes: AsyncStream<Changes>, end: @Sendable () async -> Void) {
        let duplicate = try fileCall(retryingInterrupts: true) { fcntl(rawValue, F_DUPFD_CLOEXEC, 0) }
        let closed = Deferred<Void, Never>()
        let (changes, continuation) = AsyncStream<Changes>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let deliver = { (seen: Changes) in
            switch continuation.yield(seen) {
            case .dropped(let unread): continuation.yield(seen.union(unread))
            default: ()
            }
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: duplicate, eventMask: DispatchSource.FileSystemEvent(rawValue: watched.rawValue))
        source.setRegistrationHandler { deliver([]) }
        source.setEventHandler { deliver(Changes(rawValue: source.data.rawValue)) }
        source.setCancelHandler {
            _ = Darwin.close(duplicate)
            closed.resolve()
        }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return (
            changes,
            {
                continuation.finish()
                await withTaskCancellationShield { _ = await closed.outcome() }
            }
        )
    }
}

extension FSEventStreamEventId {
    fileprivate static let sinceNow = Self(kFSEventStreamEventIdSinceNow)

    fileprivate var isCursor: Bool { self != 0 && self != .sinceNow }
}

extension UUID { fileprivate init(_ identifier: CFUUID) { unsafe self.init(uuid: unsafeBitCast(CFUUIDGetUUIDBytes(identifier), to: uuid_t.self)) } }
