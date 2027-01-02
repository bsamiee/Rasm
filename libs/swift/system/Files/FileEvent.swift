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

        fileprivate static let dropped: Self = [.userDropped, .kernelDropped]
        fileprivate var needsRescan: Bool { !isDisjoint(with: [.mustScanSubDirs, .rootChanged, .dropped, .eventIdsWrapped, .mount, .unmount]) }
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
        @Init(.internal, default: []) private let loss: Flags

        init(_ entries: [(fields: Fields, flags: Flags, id: FSEventStreamEventId)], roots: [FilePath], mount: FilePath? = nil, history: History?, departed: Bool = false) {
            self.init(count: entries.count, roots: roots, mount: mount, history: history, departed: departed, incomplete: false) { entries[$0] }
        }

        fileprivate init(count: Int, roots: [FilePath], mount: FilePath?, history: History?, departed: Bool, incomplete: Bool, entry: (Int) -> (Fields, Flags, FSEventStreamEventId)) {
            let root = roots.first ?? "/"
            let replacement: Flags = [.rootChanged, .itemRenamed, .itemRemoved, .itemCreated]
            var moved = departed
            var seen: Flags = incomplete ? .userDropped : []
            var latest: FSEventStreamEventId = 0
            let events: [FileEvent] = Array(capacity: count) { output in
                (0..<count).forEach { index in
                    let (fields, flags, id) = entry(index)
                    seen.formUnion(flags)
                    switch FileEvent(fields, flags: flags, id: id, mount: mount, root: root) {
                    case nil where !flags.isDisjoint(with: .dropped): break
                    case nil: seen.insert(.userDropped)
                    case let event?:
                        moved = moved || mount != nil && !flags.isDisjoint(with: replacement) && event.path == root
                        latest = max(latest, event.id)
                        output.append(event)
                    }
                }
            }
            let lost = seen.intersection([.dropped, .eventIdsWrapped]).union(moved ? .rootChanged : [])
            self = Self(events: events, needsRescan: seen.needsRescan, history: seen.needsRescan ? nil : history?.advanced(to: latest)).rescanning(roots, because: lost)
        }

        fileprivate func rescanning(_ roots: [FilePath], because cause: Flags) -> Self {
            switch loss.union(cause) {
            case loss: return self
            case let combined:
                let scans = roots.uniqued().map { root in FileEvent(path: root, flags: combined.union(.mustScanSubDirs), id: 0) }
                return Self(events: scans + events.dropFirst(loss.isEmpty ? 0 : scans.count), needsRescan: true, history: nil, loss: combined)
            }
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
                    historyIsComplete = historyIsComplete && isNext && (delivery.ordinal == 0 || !delivery.batch.needsRescan)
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
            path = Self.path(entry?[kFSEventStreamEventExtendedDataPathKey])
            inode = entry?[kFSEventStreamEventExtendedFileIDKey].flatMap { value in decodedProperty(value, as: UInt64.self) }.map(Inode.init(_:))
            documentIdentifier = entry?[kFSEventStreamEventExtendedDocIDKey].flatMap { value in decodedProperty(value, as: Int.self) }
        }

        fileprivate static func path(_ value: Any?) -> FilePath? { (value as? String).flatMap { path in path.utf8.contains(0) ? nil : FilePath(path) } }
    }

    @safe actor Stream {
        enum Target: Sendable {
            case host([URL], excluding: [URL])
            case selection([FilePath], matching: @Sendable (FilePath) -> Bool)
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
            let scope: History.Scope?
            let mode: Mode

            enum Mode: Sendable {
                case entries(Volume?)
                case selection(@Sendable (FilePath) -> Bool)

                var configuration: (flags: Int, volume: Volume?) {
                    switch self {
                    case .entries(let volume): (kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateWithDocID, volume)
                    case .selection: (0, nil)
                    }
                }
            }

            var eventBound: FSEventStreamEventId {
                mode.configuration.volume.map { FSEventsGetLastEventIdForDeviceBeforeTime($0.device, Date.now.timeIntervalSince1970) } ?? FSEventsGetCurrentEventId()
            }

            init(_ target: Target) throws(FileError) {
                switch target {
                case .selection(let selected, matching: let match):
                    try FileError.require(selected.allSatisfy { FilePath($0.string) == $0 }, .watchFailed(selected))
                    (paths, roots, exclusions, scope, mode) = (selected, selected, [], nil, .selection(match))
                case .host(let files, excluding: let excluded):
                    paths = Array(try files.map(Self.absolutePath).uniqued())
                    exclusions = try excluded.map(Self.absolutePath)
                    mode = .entries(nil)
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
                    mode = .entries(mounted)
                    scope = mounted.database.map { database in .volume(root: path, database: database, identifier: mounted.identifier) }
                }
                try FileError.require(exclusions.count <= 8, .exclusionFailed(exclusions))
            }

            var isMounted: Bool { mode.configuration.volume.map { volume in (try? Volume(at: volume.mount)) == volume } ?? true }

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

        actor Operations {
            private nonisolated let queue = DispatchSerialQueue(label: String(reflecting: Operations.self), qos: .utility)
            private let request: () -> Void
            private let stop: (() -> Void)?
            nonisolated let retire: @Sendable () -> Void

            nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

            init(flush: @escaping @Sendable () -> Void, retire: @escaping @Sendable () -> Void) {
                request = flush
                stop = nil
                self.retire = retire
            }

            init(watching watch: Watch, since: FSEventStreamEventId?, selfEvents: SelfEvents, latency: Duration, for owner: Stream) throws(FileError) {
                let watched: Int = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer
                let own: Int = selfEvents == .ignore ? kFSEventStreamCreateFlagIgnoreSelf : kFSEventStreamCreateFlagMarkSelf
                let registration = Stream.callbacks.register(owner)
                var context = unsafe FSEventStreamContext(version: 0, info: registration.context, retain: nil, release: nil, copyDescription: nil)
                let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in unsafe Stream.callbacks[info]?.receive(count, paths, flags, ids) }
                let paths = watch.paths.map(\.string) as CFArray
                let cursor = since ?? .sinceNow
                let interval = latency / .seconds(1)
                let (extended, volume) = watch.mode.configuration
                let options = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | extended | watched | own | (since == nil ? 0 : kFSEventStreamCreateFlagFullHistory))
                let created: FSEventStreamRef? =
                    switch volume {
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
                    case nil:
                        request = { unsafe FSEventStreamFlushSync(created) }
                        stop = {
                            unsafe FSEventStreamStop(created)
                            unsafe FSEventStreamInvalidate(created)
                            unsafe FSEventStreamRelease(created)
                        }
                        retire = { registration.cancel() }
                    case let failure?:
                        unsafe FSEventStreamInvalidate(created)
                        unsafe FSEventStreamRelease(created)
                        throw failure
                    }
                }
            }

            isolated deinit { stop?() }

            func flush(for owner: Stream) throws(FileError) {
                try FileError.checkCancellation()
                try FileError.require(owner.isActive, .cancelled)
                request()
            }
        }

        private static let callbacks = CallbackRegistry<Stream>()
        private nonisolated let output: Mutex<ThrowingStream<Delivery, FileError>.Continuation?>
        private nonisolated var isActive: Bool { output.withLock { $0 != nil } }
        private let queue = DispatchSerialQueue(label: String(reflecting: FileEvent.self))
        private var session: (watch: Watch, operations: Operations, history: History?, ordinal: UInt64)?

        fileprivate init(continuation: ThrowingStream<Delivery, FileError>.Continuation) {
            output = Mutex(continuation)
            continuation.onTermination = { [self] _ in
                output.withLock { $0 = nil }
                enqueue { stream in stream.session.take()?.operations.retire() }
            }
        }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        fileprivate nonisolated func enqueue(_ work: @escaping @Sendable (isolated Stream) -> Void) { queue.async { [self] in assumeIsolated(work) } }

        fileprivate nonisolated func finish(throwing failure: FileError? = nil) { output.withLock { $0.take() }?.finish(throwing: failure) }

        fileprivate func start(
            _ target: Target, since previous: History?, selfEvents: SelfEvents, latency: Duration,
            attaching: @Sendable (Watch, FSEventStreamEventId?, SelfEvents, Duration, Stream) throws(FileError) -> Operations
        ) {
            switch target {
            case _ where !isActive: return
            case .host([], _), .selection([], _): finish()
            default:
                do throws(FileError) {
                    let watch = try Watch(target)
                    try FileError.require(latency >= .zero, .system(.invalidArgument, at: watch.roots.first))
                    let opening =
                        watch.scope.map { scope in History(id: watch.eventBound, scope: scope, exclusions: Set(watch.exclusions), selfEvents: selfEvents).opening(since: previous) }
                        ?? Batch(events: [], needsRescan: true, history: nil)
                    let replay = opening.needsRescan ? nil : opening.history?.id
                    try FileError.require(isActive, .cancelled)
                    session = (watch, try attaching(watch, replay, selfEvents, latency, self), nil, 0)
                    try FileError.require(watch.isMounted, .watchFailed(watch.roots))
                    publish(opening, departed: false)
                } catch { finish(throwing: error) }
            }
        }

        fileprivate func flush() async { try? await session?.operations.flush(for: self) }

        func publish(_ batch: Batch, departed: Bool) {
            let delivery = session.map { Delivery(ordinal: $0.ordinal, batch: batch, roots: $0.watch.roots) }
            let continuation = output.withLock { $0 }
            switch delivery.flatMap({ continuation?.yield($0) }) {
            case nil, .terminated: return
            case _ where departed: finish()
            default:
                session?.history = batch.history
                session?.ordinal &+= 1
            }
        }

        private nonisolated func receive(_ count: Int, _ paths: UnsafeMutableRawPointer, _ flags: UnsafePointer<FSEventStreamEventFlags>, _ ids: UnsafePointer<FSEventStreamEventId>) {
            let active = assumeIsolated { stream in stream.session }
            let watch = active?.watch
            let indices = 0..<count
            lazy var fields = unsafe Unmanaged<NSArray>.fromOpaque(paths).takeUnretainedValue()
            switch watch?.mode {
            case nil: return
            case .selection(let matches)?
            where fields.count == count
                && !indices.contains(where: { index in
                    let event = unsafe Flags(rawValue: flags[index])
                    return event.needsRescan || !event.contains(.historyDone) && (!(unsafe ids[index].isCursor) || (Fields.path(fields[index]).map(matches) ?? true))
                }):
                return
            case .selection?:
                let detached = indices.contains { index in unsafe Flags(rawValue: flags[index]).contains(.rootChanged) }
                let change = Batch(events: [], needsRescan: true, history: nil).rescanning(watch?.roots ?? [], because: detached ? .rootChanged : [])
                assumeIsolated { $0.publish(change, departed: detached) }
            case .entries(let volume)?:
                let departed = volume != nil && indices.contains { index in !(unsafe Flags(rawValue: flags[index])).isDisjoint(with: [.mount, .unmount, .rootChanged]) } && watch?.isMounted == false
                let available = fields.count
                let batch = Batch(count: count, roots: watch?.roots ?? [], mount: volume?.mount, history: active?.history, departed: departed, incomplete: available != count) { index in
                    unsafe (Fields(index < available ? fields[index] as? NSDictionary : nil), Flags(rawValue: flags[index]), ids[index])
                }
                assumeIsolated { $0.publish(batch, departed: departed) }
            }
        }
    }

    private struct Route: Equatable, Sendable {
        struct Directory: Equatable, Sendable {
            let ancestor: FilePath
            let root: FilePath
            let identity: Stat.Identity?
            let readOnly: Bool
            let caseSensitive: Bool

            init(_ parent: FilePath) {
                let found = parent.ancestors.firstNonNil { path -> (FilePath, Stat.Identity)? in
                    switch try? path.stat() {
                    case let status? where status.type == .directory: (path, status.identity)
                    default: nil
                    }
                }
                ancestor = found?.0 ?? parent
                identity = found?.1
                root = (try? ancestor.resolved()) ?? ancestor
                let volume = try? root.url.resourceValues(forKeys: [.volumeIsReadOnlyKey, .volumeSupportsCaseSensitiveNamesKey])
                readOnly = volume?.volumeIsReadOnly == true
                caseSensitive = volume?.volumeSupportsCaseSensitiveNames == true
            }
        }

        let directory: Directory
        let path: FilePath
        let descendants: Bool

        static func following(_ paths: [FilePath]) -> [Self] {
            var links: [FilePath] = []
            let targets = paths.map { path in (try? path.followingLinks(allowingPartial: true) { links.append($0) }) ?? path }
            let aliases = Set(links)
            var directories: [FilePath: Directory] = [:]
            return chain(links, targets).uniqued().compactMap { place in
                let parent = place.removingLastComponent()
                let directory = directories[parent] ?? Directory(parent)
                directories[parent] = directory
                let link = aliases.contains(place)
                let selected = directory.root == directory.ancestor ? place : directory.root.appending(place.components.dropFirst(directory.ancestor.components.count))
                let descendants = !link && (try? selected.stat(followTargetSymlink: false).type) == .directory
                return link && directory.readOnly ? nil : Self(directory: directory, path: selected, descendants: descendants)
            }
        }

        func isAffected(by change: FilePath) -> Bool {
            func same(_ expected: FilePath.Component, _ actual: FilePath.Component) -> Bool {
                expected == actual || (directory.caseSensitive ? expected.string == actual.string : expected.string.caseInsensitiveCompare(actual.string) == .orderedSame)
            }
            return descendants ? zip(path.components, change.components).allSatisfy(same) : path.components.starts(with: change.components, by: same)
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
            case (false, _, _) where !id.isCursor && !(id == 0 && flags.needsRescan): nil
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
        attaching: @escaping @Sendable (Stream.Watch, FSEventStreamEventId?, SelfEvents, Duration, Stream) throws(FileError) -> Stream.Operations = Stream.Operations.init(
            watching:since:selfEvents:latency:for:)
    ) -> Watcher {
        let (deliveries, continuation) = ThrowingStream<Delivery, FileError>.makeStream(bufferingPolicy: .bufferingNewest(max(1, pendingBatches)))
        let stream = Stream(continuation: continuation)
        stream.enqueue { stream in stream.start(target, since: history, selfEvents: selfEvents, latency: latency, attaching: attaching) }
        return Watcher(deliveries: deliveries, flush: { await stream.flush() }, cancel: { stream.finish() })
    }

    public static func changes(
        of files: [URL], selfEvents: SelfEvents = .include, latency: Duration = .zero, accepting matches: @escaping @Sendable (FileEvent) -> Bool = { _ in true }
    ) -> some AsyncSequence<Void, FileError> & Sendable { changes(of: files, accepting: matches, registering: registration(selfEvents, latency: latency)) }

    private static func registration(_ selfEvents: SelfEvents, latency: Duration) -> @Sendable ([FilePath], @escaping @Sendable (FilePath) -> Bool) -> Watcher {
        { roots, matches in events(.selection(roots, matching: matches), selfEvents: selfEvents, latency: latency, pendingBatches: 1) }
    }

    private static func changes(
        of files: [URL], accepting accepts: @escaping @Sendable (FileEvent) -> Bool = { _ in true },
        registering register: @escaping @Sendable ([FilePath], @escaping @Sendable (FilePath) -> Bool) -> Watcher
    ) -> some AsyncSequence<Void, FileError> & Sendable {
        PerIterator {
            ThrowingStream<Void, FileError>(bufferingPolicy: .bufferingNewest(1)) { requests async throws(FileError) in
                let paths = Array(try files.map(Stream.Watch.absolutePath).uniqued())
                func open(_ routes: [Route]) -> Watcher.AsyncIterator? {
                    let roots = Array(routes.lazy.map(\.directory.root).uniqued())
                    let matches: @Sendable (FilePath) -> Bool = { path in !path.isAbsolute || routes.contains { $0.isAffected(by: path) } }
                    let incoming = roots.isEmpty || Task.isCancelled ? nil : register(roots, matches)
                    switch incoming {
                    case let watch? where Task.isCancelled:
                        watch.cancel()
                        return nil
                    default: return incoming?.makeAsyncIterator()
                    }
                }
                var selected = Route.following(paths)
                var batches = open(selected)
                var previous: Watcher.AsyncIterator?
                while let batch = try await batches?.next(isolation: nil), !Task.isCancelled {
                    switch previous.take() {
                    case .some: break
                    case nil
                    where batch.needsRescan || batch.events.isEmpty
                        || batch.events.contains(where: { event in !event.flags.contains(.historyDone) && accepts(event) && selected.contains { $0.isAffected(by: event.path) } }):
                        break
                    case nil: continue
                    }
                    switch Route.following(paths) {
                    case _ where Task.isCancelled: return
                    case selected where !batch.events.contains(where: { $0.flags.contains(.rootChanged) }): requests.yield()
                    case let current:
                        previous = batches
                        selected = current
                        batches = open(current)
                    }
                }
            }
        }
    }

    public static func values<Value: Equatable & Sendable, Failure: Error>(
        of files: [URL], selfEvents: SelfEvents = .include, latency: Duration = .zero, _ read: @escaping @Sendable () async throws(Failure) -> Value
    ) -> some AsyncSequence<Result<Value, Failure>, FileError> & Sendable { values(of: files, registering: registration(selfEvents, latency: latency), read) }

    static func values<Value: Equatable & Sendable, Failure: Error>(
        of files: [URL], registering register: @escaping @Sendable ([FilePath], @escaping @Sendable (FilePath) -> Bool) -> Watcher, _ read: @escaping @Sendable () async throws(Failure) -> Value
    ) -> some AsyncSequence<Result<Value, Failure>, FileError> & Sendable {
        changes(of: files, registering: register).compactMap { @concurrent _ in
            let value = Task.isCancelled ? nil : await Result(catching: read)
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
