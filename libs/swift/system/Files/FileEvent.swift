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
            case let cursor? where id.isCursor && cursor.advanced(to: id) == self: Batch(events: [], needsRescan: false, history: cursor)
            default: Batch(events: [], needsRescan: true, history: id.isCursor ? self : nil)
            }
        }

        fileprivate func advanced(to latest: FSEventStreamEventId) -> Self? { id.isCursor ? Self(id: max(id, latest), scope: scope, exclusions: exclusions, selfEvents: selfEvents) : nil }
    }

    @MemberwiseInit(.internal) public struct Batch: Sendable {
        public let events: [FileEvent]
        public let needsRescan: Bool
        public let history: History?

        init(_ entries: [(fields: Fields, flags: Flags, id: FSEventStreamEventId)], roots: [FilePath], mount: FilePath? = nil, history: History?, departed: Bool = false) {
            let root = roots.first ?? "/"
            let events = entries.compactMap { entry in FileEvent(entry.fields, flags: entry.flags, id: entry.id, mount: mount, root: root) }
            let seen = entries.reduce(Flags()) { seen, entry in seen.union(entry.flags) }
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

            public mutating func next(isolation actor: isolated (any Actor)?) async throws(FileError) -> Batch? {
                try await deliveries.next(isolation: actor).map { delivery in
                    let isNext = exchange(&nextOrdinal, with: delivery.ordinal &+ 1) == delivery.ordinal
                    historyIsComplete = historyIsComplete && isNext
                    let batch = delivery.batch.rescanning(delivery.roots, because: isNext ? [] : .userDropped)
                    return historyIsComplete || batch.history == nil ? batch : Batch(events: batch.events, needsRescan: batch.needsRescan, history: nil)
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

    struct Fields: Sendable {
        let path: FilePath?
        let inode: Inode?
        let documentIdentifier: Int?

        init(_ entry: NSDictionary?) {
            path = (entry?[kFSEventStreamEventExtendedDataPathKey] as? String).flatMap { path in path.utf8.contains(0) ? nil : FilePath(path) }
            inode = entry?[kFSEventStreamEventExtendedFileIDKey].flatMap { value in decodedProperty(value, as: UInt64.self) }.map(Inode.init(_:))
            documentIdentifier = entry?[kFSEventStreamEventExtendedDocIDKey].flatMap { value in decodedProperty(value, as: Int.self) }
        }
    }

    @safe actor Stream {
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
                let (root, metadata) = try FileError.catching(at: mount) { (try mount.url.resourceValues(forKeys: [.isVolumeKey, .volumeUUIDStringKey]), try mount.stat(followTargetSymlink: false)) }
                try FileError.require(root.isVolume == true && metadata.deviceID.rawValue != 0, .watchFailed([mount]))
                (self.mount, device, inode) = (mount, metadata.deviceID.rawValue, metadata.inode)
                database = FSEventsCopyUUIDForDevice(metadata.deviceID.rawValue).map { identifier in UUID(identifier) }
                identifier = root.volumeUUIDString.flatMap(UUID.init(uuidString:))
            }
        }

        struct Watch: Sendable {
            let paths: [FilePath]
            let roots: [FilePath]
            let exclusions: [FilePath]
            let volume: Volume?
            let scope: History.Scope?

            init(_ target: Target) throws(FileError) {
                switch target {
                case .host(let files, excluding: let excluded):
                    paths = Array(try files.map(Self.absolutePath).uniqued())
                    exclusions = try excluded.map(Self.absolutePath)
                    volume = nil
                    roots = paths
                    let bindings = paths.compactMap { path -> (FilePath, UUID)? in
                        let devices = path.ancestors.lazy.map { ancestor in Result { () throws(Errno) in try ancestor.stat(followTargetSymlink: false).deviceID.rawValue } }
                        let device = devices.first { $0 != .failure(.noSuchFileOrDirectory) }?[case: \.success]
                        return device.flatMap(FSEventsCopyUUIDForDevice).map { identifier in (path, UUID(identifier)) }
                    }
                    scope = bindings.count == paths.count ? .host(Dictionary(uniqueKeysWithValues: bindings)) : nil
                case .volume(let path, mountedAt: let mountURL, excluding: let excluded):
                    let mounted = try Volume(at: Self.absolutePath(mountURL.canonical()))
                    paths = [try Self.relativePath(path)]
                    roots = [mounted.mount.appending(path.components)]
                    exclusions = try excluded.map(Self.relativePath)
                    volume = mounted
                    scope = mounted.database.map { database in .volume(root: path, database: database, identifier: mounted.identifier) }
                }
                try FileError.require(exclusions.count <= 8, .exclusionFailed(exclusions))
            }

            var isMounted: Bool { volume.map { volume in (try? Volume(at: volume.mount)) == volume } ?? true }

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
        }

        struct Operations: Sendable {
            let flush: @Sendable () -> Void
            let retire: @Sendable () -> Void

            @concurrent fileprivate func drain() async { await withTaskExecutorPreference(DispatchQueue.global(qos: .utility)) { flush() } }
        }

        @safe private final class Handle: Sendable {
            let registration: CallbackRegistry<Stream>.Registration
            private let stream: Mutex<FSEventStreamRef>

            init(watching watch: Watch, since: FSEventStreamEventId?, selfEvents: SelfEvents, latency: Duration, for owner: Stream) throws(FileError) {
                let extended: Int = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateWithDocID
                let watched: Int = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
                let own: Int = selfEvents == .ignore ? kFSEventStreamCreateFlagIgnoreSelf : kFSEventStreamCreateFlagMarkSelf
                registration = Stream.callbacks.register(owner)
                var context = unsafe FSEventStreamContext(version: 0, info: registration.context, retain: nil, release: nil, copyDescription: nil)
                let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, eventIds in
                    let fields = unsafe Unmanaged<NSArray>.fromOpaque(eventPaths).takeUnretainedValue()
                    var entries = (0..<count).map { index in unsafe (Fields(index < fields.count ? fields[index] as? NSDictionary : nil), Flags(rawValue: eventFlags[index]), eventIds[index]) }
                    entries.append(contentsOf: fields.count > count ? [(Fields(nil), .userDropped, 0)] : [])
                    unsafe Stream.callbacks[info]?.assumeIsolated { stream in stream.receive(entries) }
                }
                let paths = watch.paths.map(\.string) as CFArray
                let cursor = since ?? .sinceNow
                let interval = latency / .seconds(1)
                let options = FSEventStreamCreateFlags(extended | watched | own | (since == nil ? 0 : kFSEventStreamCreateFlagFullHistory))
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

            func flush() { unsafe stream.withLock { stream in unsafe FSEventStreamFlushSync(stream) } }
        }

        private static let callbacks = CallbackRegistry<Stream>()
        private let continuation: ThrowingStream<Delivery, FileError>.Continuation
        private let queue = DispatchSerialQueue(label: String(reflecting: FileEvent.self))
        private var session: (watch: Watch, operations: Operations, history: History?, ordinal: UInt64)?

        fileprivate init(continuation: ThrowingStream<Delivery, FileError>.Continuation) {
            self.continuation = continuation
            continuation.onTermination = { [self] _ in enqueue { stream in stream.session.take()?.operations.retire() } }
        }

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
                    let opening =
                        watch.scope.map { scope in
                            let bound = watch.volume.map { FSEventsGetLastEventIdForDeviceBeforeTime($0.device, Date.now.timeIntervalSince1970) } ?? FSEventsGetCurrentEventId()
                            return History(id: bound, scope: scope, exclusions: Set(watch.exclusions), selfEvents: selfEvents).opening(since: previous)
                        } ?? Batch(events: [], needsRescan: true, history: nil)
                    let replay = opening.needsRescan ? nil : opening.history?.id
                    session = (watch, try attaching(watch, replay, selfEvents, latency, self), nil, 0)
                    try FileError.require(watch.isMounted, .watchFailed(watch.roots))
                    publish(opening, departed: false)
                } catch { continuation.finish(throwing: error) }
            }
        }

        fileprivate func flush() async {
            let draining = session?.operations
            await draining?.drain()
            extendLifetime(draining)
        }

        func publish(_ batch: Batch, departed: Bool) {
            let delivery = session.map { Delivery(ordinal: $0.ordinal, batch: batch, roots: $0.watch.roots) }
            switch delivery.map(continuation.yield) {
            case nil, .terminated: return
            case _ where departed: continuation.finish()
            default:
                session?.history = batch.history
                session?.ordinal &+= 1
            }
        }

        private func receive(_ entries: [(Fields, Flags, FSEventStreamEventId)]) {
            switch session?.watch {
            case let watch?:
                let departed = entries.contains { _, flags, _ in !flags.isDisjoint(with: [.mount, .unmount, .rootChanged]) } && !watch.isMounted
                publish(Batch(entries, roots: watch.roots, mount: watch.volume?.mount, history: session?.history, departed: departed), departed: departed)
            case nil: break
            }
        }
    }

    private struct Route: Equatable, Sendable {
        let roots: [URL]
        let places: [FilePath]

        init(to file: URL) {
            switch FilePath(file) {
            case let path?:
                var links: [FilePath] = []
                let target = try? path.followingLinks { links.append($0) }
                links.append(target ?? path)
                places = Array(links.uniqued())
                roots = Array(
                    places.lazy.map { place in
                        let parent = place.removingLastComponent()
                        return (parent.ancestors.first { ancestor in (try? ancestor.stat().type) == .directory } ?? parent).url
                    }.uniqued())
            case nil: (roots, places) = ([file.deletingLastPathComponent()], ["/"])
            }
        }

        func isAffected(by event: FileEvent) -> Bool { event.flags != .historyDone && places.contains { place in place.starts(with: event.path) || event.path.starts(with: place) } }
    }

    private struct Changes: AsyncSequence, Sendable {
        let files: [URL]
        let register: @Sendable ([URL]) -> Watcher

        func makeAsyncIterator() -> ThrowingStream<Void, FileError>.AsyncIterator {
            ThrowingStream<Void, FileError>(bufferingPolicy: .bufferingNewest(1)) { requests async throws(FileError) in
                func open(_ routes: [Route]) -> Watcher.AsyncIterator? {
                    switch routes {
                    case []: nil
                    case _ where Task.isCancelled: nil
                    default: register(Array(routes.lazy.flatMap(\.roots).uniqued())).makeAsyncIterator()
                    }
                }
                var selected = files.map(Route.init(to:))
                var batches = open(selected)
                var previous: Watcher.AsyncIterator?
                while let batch = try await batches?.next(), !Task.isCancelled {
                    switch previous.take() {
                    case .some: break
                    case nil where batch.needsRescan || batch.events.isEmpty || batch.events.contains(where: { event in selected.contains { $0.isAffected(by: event) } }): break
                    default: continue
                    }
                    switch files.map(Route.init(to:)) {
                    case _ where Task.isCancelled: return
                    case selected:
                        switch requests.yield(()) {
                        case .terminated: return
                        default: break
                        }
                    case let current:
                        previous = batches
                        selected = current
                        batches = open(current)
                    }
                }
            }.makeAsyncIterator()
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
        stream.enqueue { stream in stream.start(target, since: history, selfEvents: selfEvents, latency: latency, attaching: attaching) }
        return Watcher(deliveries: deliveries, flush: { await stream.flush() }, cancel: { continuation.finish() })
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
            let value = Task.isCancelled ? nil : await Result(catching: read)
            return Task.isCancelled ? nil : value
        }.removeDuplicates { previous, next in
            switch (previous, next) {
            case (.success(let previous), .success(let next)): previous == next
            case (.success, .failure), (.failure, _): false
            }
        }
    }

    private static func rescan(_ path: FilePath, because cause: Flags) -> Self { Self(path: path, flags: cause.union(.mustScanSubDirs), id: 0) }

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
        switch try document.status(followingLinks: false) {
        case nil: return [:]
        case let status? where status.type != .directory: return [path: status.revision]
        case let status?:
            let package = try FileError.catching(at: path) { try document.resourceValues(forKeys: [.isPackageKey]).isPackage }
            let descend = try FileError.require(package, or: .system(.ioError, at: path))
            var revisions: [FilePath: Stat.Revision] = [:]
            try path.forEachEntry(descending: descend) { (entry: FilePath, item: Stat) throws(FileError) in
                try FileError.require(revisions.updateValue(item.revision, forKey: entry) == nil, .system(.resourceBusy, at: entry))
            }
            try FileError.require(revisions[path] == status.revision, .system(.resourceBusy, at: path))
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
