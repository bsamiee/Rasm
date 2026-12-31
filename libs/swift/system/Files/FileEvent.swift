internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
public import CoreServices.FSEvents
internal import Darwin
internal import Dispatch
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Synchronization
public import System

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.internal) public struct FileEvent: Equatable, Sendable {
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

        fileprivate var needsRescan: Bool { !isDisjoint(with: [.mustScanSubDirs, .rootChanged, .userDropped, .kernelDropped, .eventIdsWrapped, .mount, .unmount]) }
    }

    public struct History: Codable, Hashable, Sendable {
        enum Scope: Codable, Hashable, Sendable {
            case host([FilePath: UUID])
            case volume(root: FilePath, database: UUID, identifier: UUID?)
        }

        public let id: FSEventStreamEventId
        let scope: Scope
        let exclusions: Set<FilePath>
        let selfEvents: SelfEvents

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

        func opening(since previous: History?) -> Batch {
            switch previous {
            case let cursor? where id.isCursor && cursor.id.isCursor && cursor.id <= id && cursor.scope == scope && cursor.exclusions == exclusions && cursor.selfEvents == selfEvents:
                Batch(events: [], needsRescan: false, history: cursor)
            default: Batch(events: [], needsRescan: true, history: advanced(to: id))
            }
        }

        fileprivate func advanced(to latest: FSEventStreamEventId) -> Self? {
            id.isCursor ? Self(id: max(id, latest), scope: scope, exclusions: exclusions, selfEvents: selfEvents) : nil
        }
    }

    public struct Batch: Sendable {
        public let events: [FileEvent]
        public let needsRescan: Bool
        public let history: History?

        init(events: [FileEvent], needsRescan: Bool, history: History?) { (self.events, self.needsRescan, self.history) = (events, needsRescan, history) }

        init(_ entries: [(fields: Fields, flags: Flags, id: FSEventStreamEventId)], roots: [FilePath], mount: FilePath? = nil, history: History?, departed: Bool = false) {
            let root = roots.first ?? "/"
            let events = entries.compactMap { entry in FileEvent(entry.fields, flags: entry.flags, id: entry.id, mount: mount, root: root) }
            let seen = entries.reduce(into: Flags()) { seen, entry in seen.formUnion(entry.flags) }
            let moved = mount != nil && events.contains { event in event.path == root && !event.flags.isDisjoint(with: [.rootChanged, .itemRenamed, .itemRemoved, .itemCreated]) }
            let lost = seen.intersection([.userDropped, .kernelDropped, .eventIdsWrapped]).union(events.count == entries.count ? [] : .userDropped).union(departed || moved ? .rootChanged : [])
            self = Self(events: events, needsRescan: seen.needsRescan, history: seen.needsRescan ? nil : history?.advanced(to: events.lazy.map(\.id).max() ?? 0)).rescanning(roots, because: lost)
        }

        fileprivate func rescanning(_ roots: [FilePath], because cause: Flags) -> Self {
            cause.isEmpty ? self : Self(events: roots.uniqued().map { root in FileEvent.rescan(root, because: cause) } + events, needsRescan: true, history: nil)
        }
    }

    struct Delivery: Sendable {
        let ordinal: UInt64
        let batch: Batch
        let roots: [FilePath]
    }

    public struct Watcher: AsyncSequence, Sendable {
        public struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
            private var deliveries: EndingIterator<ThrowingStream<Delivery, FileError>.AsyncIterator>
            private var nextOrdinal: UInt64 = 0
            private var historyIsComplete = true

            fileprivate init(_ deliveries: EndingIterator<ThrowingStream<Delivery, FileError>.AsyncIterator>) { self.deliveries = deliveries }

            public mutating func next() async throws(FileError) -> Batch? { try await next(isolation: #isolation) }

            public mutating func next(isolation actor: isolated (any Actor)?) async throws(FileError) -> Batch? {
                try await deliveries.next(isolation: actor).map { delivery in
                    let isNext = exchange(&nextOrdinal, with: delivery.ordinal &+ 1) == delivery.ordinal
                    historyIsComplete = historyIsComplete && isNext
                    let batch = delivery.batch.rescanning(delivery.roots, because: isNext ? [] : .userDropped)
                    return Batch(events: batch.events, needsRescan: batch.needsRescan, history: historyIsComplete ? batch.history : nil)
                }
            }
        }

        private let deliveries: SingleReader<ThrowingStream<Delivery, FileError>>
        private let flushing: @Sendable () async -> Void
        private let cancellation: @Sendable () -> Void

        init(deliveries: ThrowingStream<Delivery, FileError>, flush: @escaping @Sendable () async -> Void, cancel: @escaping @Sendable () -> Void) {
            (self.deliveries, flushing, cancellation) = (deliveries.singleReader(), flush, cancel)
        }

        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(deliveries.makeAsyncIterator()) }

        public func flush() async { await flushing() }

        public func cancel() { cancellation() }
    }

    // --- [REGISTRATION]

    @safe actor Stream {
        private static let callbacks = CallbackRegistry<Stream>()

        enum Target: Sendable {
            case host([URL], excluding: [URL])
            case volume(FilePath, mountedAt: URL, excluding: [FilePath])
        }

        struct Volume: Equatable, Sendable {
            let mount: FilePath
            let device: dev_t
            let inode: Inode
            let database: UUID?
            let identifier: UUID?

            init(at mount: FilePath) throws(FileError) {
                let (root, metadata) = try FileError.catching(at: mount) {
                    (try mount.url.resourceValues(forKeys: [.isVolumeKey, .volumeUUIDStringKey]), try mount.stat(followTargetSymlink: false))
                }
                try FileError.require(root.isVolume == true && metadata.deviceID.rawValue != 0, .watchFailed([mount]))
                (self.mount, device, inode) = (mount, metadata.deviceID.rawValue, metadata.inode)
                database = FSEventsCopyUUIDForDevice(metadata.deviceID.rawValue).map { identifier in UUID(identifier) }
                identifier = root.volumeUUIDString.flatMap(UUID.init(uuidString:))
            }
        }

        struct Watch: Sendable {
            let paths: [FilePath]
            let exclusions: [FilePath]
            let volume: Volume?
            let scope: History.Scope?

            init(_ target: Target) throws(FileError) {
                switch target {
                case .host(let files, excluding: let excluded):
                    paths = try files.map(Self.absolutePath)
                    exclusions = try excluded.map(Self.absolutePath)
                    volume = nil
                    let roots = Set(paths)
                    let bindings = roots.compactMap { path -> (FilePath, UUID)? in
                        let devices = path.ancestors.lazy.map { ancestor in Result { () throws(Errno) in try ancestor.stat(followTargetSymlink: false).deviceID.rawValue } }
                        let device = devices.first { $0 != .failure(.noSuchFileOrDirectory) }?[case: \.success]
                        return device.flatMap(FSEventsCopyUUIDForDevice).map { identifier in (path, UUID(identifier)) }
                    }
                    scope = bindings.count == roots.count ? .host(Dictionary(uniqueKeysWithValues: bindings)) : nil
                case .volume(let path, mountedAt: let mountURL, excluding: let excluded):
                    let mounted = try Volume(at: Self.absolutePath(mountURL.canonical()))
                    paths = [try Self.relativePath(path)]
                    exclusions = try excluded.map(Self.relativePath)
                    volume = mounted
                    scope = mounted.database.map { database in .volume(root: path, database: database, identifier: mounted.identifier) }
                }
                try FileError.require(exclusions.count <= 8, .exclusionFailed(exclusions))
            }

            static func absolutePath(_ url: URL) throws(FileError) -> FilePath {
                switch FilePath(url) {
                case let path? where url.isFileURL && path.isAbsolute && FilePath(path.string) == path: path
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

            var isMounted: Bool { volume.map { volume in (try? Volume(at: volume.mount)) == volume } ?? true }
        }

        struct Operations: Sendable {
            let flush: @Sendable () -> Void
            let retire: @Sendable () -> Void

            @concurrent fileprivate func drain() async { await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) { flush() } }
        }

        private final class Session {
            let watch: Watch
            let operations: Operations
            private let continuation: ThrowingStream<Delivery, FileError>.Continuation
            private var history: History?
            private var ordinal: UInt64 = 0

            init(_ watch: Watch, operations: Operations, continuation: ThrowingStream<Delivery, FileError>.Continuation) {
                (self.watch, self.operations, self.continuation) = (watch, operations, continuation)
            }

            deinit {
                operations.retire()
                continuation.finish()
            }

            func delivering(_ batch: Batch, departed: Bool) -> Session? {
                continuation.yield(Delivery(ordinal: ordinal, batch: batch, roots: watch.roots))
                (history, ordinal) = (batch.history, ordinal &+ 1)
                return departed ? nil : self
            }

            func receiving(_ entries: [(Fields, Flags, FSEventStreamEventId)]) -> Session? {
                let departed = entries.contains { _, flags, _ in !flags.isDisjoint(with: [.mount, .unmount, .rootChanged]) } && !watch.isMounted
                return delivering(Batch(entries, roots: watch.roots, mount: watch.volume?.mount, history: history, departed: departed), departed: departed)
            }
        }

        @safe private final class Handle: Sendable {
            let registration: CallbackRegistry<Stream>.Registration
            private let stream: Mutex<FSEventStreamRef>

            init(watching watch: Watch, since: FSEventStreamEventId?, selfEvents: SelfEvents, latency: Duration, for owner: Stream) throws(FileError) {
                let extended: Int = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateWithDocID
                let watched: Int = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagMarkSelf | kFSEventStreamCreateFlagNoDefer
                let chosen: Int = (selfEvents == .ignore ? kFSEventStreamCreateFlagIgnoreSelf : 0) | (since == nil ? 0 : kFSEventStreamCreateFlagFullHistory)
                registration = Stream.callbacks.register(owner)
                var context = unsafe FSEventStreamContext(version: 0, info: registration.context, retain: nil, release: nil, copyDescription: nil)
                let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, eventIds in
                    let fields = unsafe Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue()
                    let entries = (0..<count).map { index in
                        unsafe (Fields(index < fields.count ? fields[index] as? NSDictionary : nil), Flags(rawValue: eventFlags[index]), eventIds[index])
                    }
                    unsafe Stream.callbacks[info]?.assumeIsolated { stream in stream.receive(entries) }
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

            func flush() { unsafe stream.withLock { stream in unsafe FSEventStreamFlushSync(stream) } }

            deinit {
                unsafe stream.withLock { stream in
                    unsafe FSEventStreamStop(stream)
                    unsafe FSEventStreamInvalidate(stream)
                    unsafe FSEventStreamRelease(stream)
                }
            }
        }

        private let continuation: ThrowingStream<Delivery, FileError>.Continuation
        private let queue = DispatchSerialQueue(label: String(reflecting: FileEvent.self))
        private var session: Session?

        fileprivate init(continuation: ThrowingStream<Delivery, FileError>.Continuation) { self.continuation = continuation }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        fileprivate nonisolated func enqueue(_ work: @escaping @Sendable (isolated Stream) -> Void) { queue.async { [self] in assumeIsolated(work) } }

        fileprivate static func attach(_ watch: Watch, _ since: FSEventStreamEventId?, _ selfEvents: SelfEvents, _ latency: Duration, _ owner: Stream) throws(FileError) -> Operations {
            let handle = try Handle(watching: watch, since: since, selfEvents: selfEvents, latency: latency, for: owner)
            return Operations(flush: handle.flush, retire: handle.registration.cancel)
        }

        fileprivate func start(
            _ target: Target, since previous: History?, selfEvents: SelfEvents, latency: Duration,
            attaching: @Sendable (Watch, FSEventStreamEventId?, SelfEvents, Duration, Stream) throws(FileError) -> Operations
        ) {
            switch target {
            case .host(let files, _) where files.isEmpty: continuation.finish()
            default:
                do throws(FileError) {
                    let watch = try Watch(target)
                    try FileError.require(latency >= .zero, .system(.invalidArgument, at: watch.roots.first))
                    let opening = watch.scope.map { scope in
                        let bound = watch.volume.map { FSEventsGetLastEventIdForDeviceBeforeTime($0.device, Date.now.timeIntervalSince1970) } ?? FSEventsGetCurrentEventId()
                        return History(id: bound, scope: scope, exclusions: Set(watch.exclusions), selfEvents: selfEvents).opening(since: previous)
                    } ?? Batch(events: [], needsRescan: true, history: nil)
                    session = try Session(watch, operations: attaching(watch, opening.history?.id, selfEvents, latency, self), continuation: continuation)
                    try FileError.require(watch.isMounted, .watchFailed(watch.roots))
                    publish(opening, departed: false)
                } catch { continuation.finish(throwing: error) }
            }
        }

        fileprivate func stop() { session = nil }

        fileprivate func flush() async { await session?.operations.drain() }

        func publish(_ batch: Batch, departed: Bool) { session = session?.delivering(batch, departed: departed) }

        private func receive(_ entries: [(Fields, Flags, FSEventStreamEventId)]) { session = session?.receiving(entries) }
    }

    struct Fields: Sendable {
        let path: FilePath?
        let inode: Inode?
        let documentIdentifier: Int?

        init(_ entry: NSDictionary?) {
            path = (entry?[kFSEventStreamEventExtendedDataPathKey] as? String).flatMap { path in path.utf8.contains(0) ? nil : FilePath(path) }
            inode = (entry?[kFSEventStreamEventExtendedFileIDKey] as? UInt64).map(Inode.init(_:))
            documentIdentifier = entry?[kFSEventStreamEventExtendedDocIDKey] as? Int
        }
    }

    public let path: FilePath
    public let flags: Flags
    public let id: FSEventStreamEventId
    @Init(default: nil) public let inode: Inode?
    @Init(default: nil) public let documentIdentifier: Int?

    init?(_ fields: Fields, flags: Flags, id: FSEventStreamEventId, mount: FilePath? = nil, root: FilePath = FilePath("/")) {
        let path: FilePath? =
            switch (flags.contains(.historyDone), mount, fields.path) {
            case (true, let mount?, _): root.isAbsolute ? root : mount.appending(root.components)
            case (true, nil, _): root
            case (false, _, _) where !id.isCursor && !(id == 0 && flags.contains(.rootChanged)): nil
            case (false, let mount?, let stated?) where stated.isRelative: mount.lexicallyResolving(stated)
            case (false, nil, let stated?) where stated.isAbsolute: stated
            default: nil
            }
        switch path {
        case nil: return nil
        case let path? where flags.contains(.historyDone): self.init(path: path, flags: flags, id: 0)
        case let path?: self.init(path: path, flags: flags, id: id, inode: fields.inode, documentIdentifier: fields.documentIdentifier)
        }
    }

    private static func rescan(_ path: FilePath, because cause: Flags) -> Self { Self(path: path, flags: cause.union(.mustScanSubDirs), id: 0) }

    public var url: URL { path.url(isDirectory: flags.contains(.itemIsDir)) }

    public var mustScanSubDirs: Bool { flags.needsRescan }

    // --- [OBSERVATION]

    public static func events(
        of files: [URL], since history: History? = nil, excluding exclusions: [URL] = [], selfEvents: SelfEvents = .include, latency: Duration = .zero, pendingBatches: Int = 32
    ) -> Watcher { events(.host(files, excluding: exclusions), since: history, selfEvents: selfEvents, latency: latency, pendingBatches: pendingBatches) }

    public static func events(
        onVolumeMountedAt volume: URL, at path: FilePath = FilePath(), since history: History? = nil, excluding exclusions: [FilePath] = [], selfEvents: SelfEvents = .include,
        latency: Duration = .zero, pendingBatches: Int = 32
    ) -> Watcher { events(.volume(path, mountedAt: volume, excluding: exclusions), since: history, selfEvents: selfEvents, latency: latency, pendingBatches: pendingBatches) }

    static func events(
        _ target: Stream.Target, since history: History? = nil, selfEvents: SelfEvents = .include, latency: Duration = .zero, pendingBatches: Int = 32,
        attaching: @escaping @Sendable (Stream.Watch, FSEventStreamEventId?, SelfEvents, Duration, Stream) throws(FileError) -> Stream.Operations = Stream.attach
    ) -> Watcher {
        let (deliveries, continuation) = ThrowingStream<Delivery, FileError>.makeStream(bufferingPolicy: .bufferingNewest(max(1, pendingBatches)))
        let stream = Stream(continuation: continuation)
        continuation.onTermination = { _ in stream.enqueue { stream in stream.stop() } }
        stream.enqueue { stream in stream.start(target, since: history, selfEvents: selfEvents, latency: latency, attaching: attaching) }
        return Watcher(deliveries: deliveries, flush: { await stream.flush() }, cancel: { continuation.finish() })
    }

    private struct Route: Equatable, Sendable {
        let roots: [URL]
        let places: [FilePath]

        init(to file: URL) {
            switch FilePath(file).flatMap({ path in try? path.followingLinks() }) {
            case let (path, links)?:
                roots = links.map { link in link.removingLastComponent() }.filter { folder in !folder.components.isEmpty }.map(\.url) + [path.url]
                places = links + [path]
            case nil: (roots, places) = ([file.deletingLastPathComponent()], ["/"])
            }
        }

        func isAffected(by event: FileEvent) -> Bool { places.contains { place in place.starts(with: event.path) || event.path.starts(with: place) } }
    }

    private struct Changes: AsyncSequence, Sendable {
        struct AsyncIterator: AsyncIteratorProtocol, ~Sendable {
            let files: [URL]
            let register: @Sendable ([URL]) -> Watcher
            var routes: [Route] = []
            var batches: AsyncFilterSequence<Watcher>.AsyncIterator?

            mutating func next(isolation actor: isolated (any Actor)?) async throws(FileError) -> Batch? {
                let current = files.map(Route.init(to:))
                var incoming =
                    current == routes
                    ? batches
                    : register(current.flatMap(\.roots)).filter { batch in batch.needsRescan || batch.events.contains { event in current.contains { route in route.isAffected(by: event) } } }.makeAsyncIterator()
                let batch = try await incoming?.next(isolation: actor)
                (routes, batches) = (current, incoming)
                return batch
            }
        }

        let files: [URL]
        let register: @Sendable ([URL]) -> Watcher

        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(files: files, register: register) }
    }

    public static func values<Value: Equatable & Sendable, Failure: Error>(
        of files: [URL], selfEvents: SelfEvents = .include, latency: Duration = .zero, _ read: @escaping @Sendable () async throws(Failure) -> Value
    ) -> some AsyncSequence<Result<Value, Failure>, FileError> & Sendable {
        values(of: files, registering: { roots in events(of: roots, selfEvents: selfEvents, latency: latency, pendingBatches: 1) }, read)
    }

    static func values<Value: Equatable & Sendable, Failure: Error>(
        of files: [URL], registering register: @escaping @Sendable ([URL]) -> Watcher, _ read: @escaping @Sendable () async throws(Failure) -> Value
    ) -> some AsyncSequence<Result<Value, Failure>, FileError> & Sendable {
        Changes(files: files, register: register).compactMap { @concurrent _ in
            let value = await Result(catching: read)
            return Task.isCancelled ? nil : value
        }.removeDuplicates { previous, next in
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

    private static func modifications(of document: URL) throws(FileError) -> [FilePath: Stat.Revision] {
        var document = document
        document.removeAllCachedResourceValues()
        let path = try document.localPath
        var revisions: [FilePath: Stat.Revision] = [:]
        switch try document.status(followingLinks: false) {
        case nil: return revisions
        case .some:
            let isPackage = try FileError.catching(at: path) { try document.resourceValues(forKeys: [.isPackageKey]).isPackage == true }
            try path.forEachEntry(descending: isPackage) { (entry: FilePath, status: Stat) throws(FileError) in revisions[entry] = status.revision }
            return revisions
        }
    }

    static func diffModifications<Snapshot: Equatable>(before: [Snapshot], after: [Snapshot], files: [URL]) -> [URL] {
        zip(files, zip(before, after)).compactMap { file, snapshots in snapshots.0 == snapshots.1 ? nil : file }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FSEventStreamEventId {
    fileprivate static let sinceNow = Self(kFSEventStreamEventIdSinceNow)

    fileprivate var isCursor: Bool { self != 0 && self != .sinceNow }
}
