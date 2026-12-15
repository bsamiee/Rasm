public import CasePaths
public import CoreServices.FSEvents
internal import Darwin
public import Dispatch
internal import Encoding
public import Foundation
public import System

// --- [MODELS] --------------------------------------------------------------------------

public struct FileEvent: Equatable, Sendable {
    public enum SelfEvents: Codable, Hashable, Sendable {
        case include
        case ignore
    }

    public struct WatchOptions: Equatable, Sendable {
        public var selfEvents: SelfEvents
        public var latency: Duration
        public var pendingBatches: Int

        public init(selfEvents: SelfEvents = .include, latency: Duration = .zero, pendingBatches: Int = 32) {
            self.selfEvents = selfEvents
            self.latency = latency
            self.pendingBatches = max(1, pendingBatches)
        }
    }

    @OptionSet<FSEventStreamEventFlags> public struct Flags {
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
    }

    @CasePathable public enum Delivery: Sendable {
        case fresh(History?)
        case resumed
        case events([FileEvent], History?)
    }

    public struct Watcher: AsyncSequence, Sendable {
        public struct AsyncIterator: AsyncIteratorProtocol {
            fileprivate var deliveries: AsyncStream<Stream.Batch>.Iterator
            fileprivate var nextOrdinal: UInt64 = 0

            public mutating func next() async -> Result<Delivery, FileError>? { await next(isolation: #isolation) }

            public mutating func next(isolation actor: isolated (any Actor)?) async -> Result<Delivery, FileError>? {
                (await deliveries.next(isolation: actor)).map { batch in
                    defer { nextOrdinal = batch.ordinal &+ 1 }
                    return batch.result.map { delivery in
                        switch delivery {
                        case .events(let events, _) where nextOrdinal != batch.ordinal: .events([batch.rescan] + events, nil)
                        case .events, .fresh, .resumed: delivery
                        }
                    }
                }
            }
        }

        fileprivate let deliveries: AsyncStream<Stream.Batch>
        fileprivate let stream: Stream

        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(deliveries: deliveries.makeAsyncIterator()) }

        public func flush() async { await stream.flush() }

        public func cancel() { stream.enqueue { stream in stream.stop() } }
    }

    public let url: URL
    public let flags: Flags
    public let id: FSEventStreamEventId
    public let inode: Inode?
    public let documentIdentifier: Int?

    public var mustScanSubDirs: Bool { !flags.isDisjoint(with: [.mustScanSubDirs, .rootChanged, .userDropped, .kernelDropped, .eventIdsWrapped, .mount, .unmount]) }

    public static func events(of files: [URL], options: WatchOptions, since history: History? = nil, excluding exclusions: [URL] = []) -> Watcher {
        events(.host(files, excluding: exclusions), since: history, options: options)
    }

    public static func events(
        of files: [URL], since history: History? = nil, excluding exclusions: [URL] = [], selfEvents: SelfEvents = .include, latency: Duration = .zero, pendingBatches: Int = 32
    ) -> Watcher { events(.host(files, excluding: exclusions), since: history, options: WatchOptions(selfEvents: selfEvents, latency: latency, pendingBatches: pendingBatches)) }

    public static func events(onVolumeMountedAt volume: URL, options: WatchOptions, at path: FilePath = FilePath(), since history: History? = nil, excluding exclusions: [FilePath] = []) -> Watcher {
        events(.volume(path, mountedAt: volume, excluding: exclusions), since: history, options: options)
    }

    public static func events(
        onVolumeMountedAt volume: URL, at path: FilePath = FilePath(), since history: History? = nil, excluding exclusions: [FilePath] = [], selfEvents: SelfEvents = .include,
        latency: Duration = .zero, pendingBatches: Int = 32
    ) -> Watcher { events(.volume(path, mountedAt: volume, excluding: exclusions), since: history, options: WatchOptions(selfEvents: selfEvents, latency: latency, pendingBatches: pendingBatches)) }

    private static func events(_ target: Stream.Target, since history: History?, options: WatchOptions) -> Watcher {
        let (deliveries, continuation) = AsyncStream<Stream.Batch>.makeStream(bufferingPolicy: .bufferingNewest(options.pendingBatches))
        let stream = Stream(continuation: continuation)
        continuation.onTermination = { _ in stream.enqueue { stream in stream.stop() } }
        stream.enqueue { stream in stream.start(target, since: history, selfEvents: options.selfEvents, latency: options.latency) }
        return Watcher(deliveries: deliveries, stream: stream)
    }

    public static func events(of descriptor: FileDescriptor, eventMask: DispatchSource.FileSystemEvent) throws(Errno) -> AsyncStream<UInt?> {
        let duplicated = try fileCall(retryingInterrupts: true) { fcntl(descriptor.rawValue, F_DUPFD_CLOEXEC, 0) }
        let (events, continuation) = AsyncStream<UInt?>.makeStream()
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: duplicated, eventMask: eventMask)
        source.setRegistrationHandler { continuation.yield(nil) }
        source.setEventHandler { continuation.yield(source.data.rawValue) }
        source.setCancelHandler { _ = Darwin.close(duplicated) }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return events
    }

    public static func presence(of file: URL, selfEvents: SelfEvents = .include) -> some AsyncSequence<Result<Bool, FileError>, Never> & Sendable {
        events(of: [file], selfEvents: selfEvents).map { delivery in
            delivery.flatMap { _ in Result { () throws(FileError) in try FileError.ifPresent(file) { try file.filePath.stat(followTargetSymlink: false) } != nil } }
        }
    }

    public static func written<Value, Failure: Error>(_ files: [URL], during work: () async throws(Failure) -> Value) async throws(Failure) -> (value: Value, written: Result<[URL], FileError>) {
        let before = Result { () throws(FileError) in try files.map(modifications(of:)) }
        let value = try await work()
        let written = before.flatMap { before in Result { () throws(FileError) in try diffModifications(before: before, after: files.map(modifications(of:)), files: files) } }
        return (value, written)
    }

    struct NativeEvent: Sendable {
        let path: FilePath?
        let flags: Flags
        let id: FSEventStreamEventId
        let inode: Inode?
        let documentIdentifier: Int?

        func resolved(volumeMount: FilePath? = nil, root: FilePath = FilePath("/")) -> FileEvent? {
            let path: FilePath? =
                switch (flags.contains(.historyDone), volumeMount, self.path) {
                case (true, let mount, _): mount.map { $0.appending(root.components) } ?? root
                case (false, let mount?, let nativePath?): mount.lexicallyResolving(nativePath)
                case (false, nil, let nativePath?) where nativePath.isAbsolute: nativePath
                default: nil
                }
            return path.map { path in
                let url = unsafe path.withPlatformString { path in unsafe URL(fileURLWithFileSystemRepresentation: path, isDirectory: flags.contains(.itemIsDir), relativeTo: nil) }
                return FileEvent(url: url, flags: flags, id: id, inode: inode, documentIdentifier: documentIdentifier)
            }
        }
    }

    static func parseBatch(entries: [[String: Any]], flags: some Sequence<FSEventStreamEventFlags>, ids: some Sequence<FSEventStreamEventId>) -> [NativeEvent] {
        zip(entries, zip(flags, ids)).map { fields, meta in
            NativeEvent(
                path: (fields[kFSEventStreamEventExtendedDataPathKey] as? String).map { FilePath($0) }, flags: Flags(rawValue: meta.0), id: meta.1,
                inode: (fields[kFSEventStreamEventExtendedFileIDKey] as? UInt64).map(Inode.init(_:)), documentIdentifier: fields[kFSEventStreamEventExtendedDocIDKey] as? Int)
        }
    }

    static func diffModifications<Snapshot: Equatable>(before: [Snapshot], after: [Snapshot], files: [URL]) -> [URL] {
        zip(files, zip(before, after)).compactMap { file, snapshots in snapshots.0 == snapshots.1 ? nil : file }
    }

    private struct FileStamp: Equatable {
        let inode: Inode
        let device: DeviceID
        let size: Int64
        let modified: Duration

        init(_ stat: Stat) { (inode, device, size, modified) = (stat.inode, stat.deviceID, stat.size, Duration(stat.st_mtim)) }
    }

    private static func modifications(of document: URL) throws(FileError) -> [FilePath: FileStamp] {
        var document = document
        document.removeAllCachedResourceValues()
        return try FileError.ifPresent(document) { () throws(any Error) -> [FilePath: FileStamp] in
            let root = try document.resourceValues(forKeys: [.isPackageKey])
            var failure: (any Error)?
            let enumerator =
                root.isPackage == true
                ? FileManager.default.enumerator(
                    at: document, includingPropertiesForKeys: [], options: .producesRelativePathURLs,
                    errorHandler: { (_: URL, error: any Error) -> Bool in
                        failure = error
                        return false
                    }) : nil
            let entries: [URL] = enumerator?.compactMap { (entry: Any) -> URL? in entry as? URL } ?? []
            return switch failure {
            case let error?: throw error
            case nil:
                try Dictionary(
                    ([document] + entries).map { entry in
                        let path = entry.filePath
                        return (path, FileStamp(try path.stat(followTargetSymlink: false)))
                    }, uniquingKeysWith: { _, last in last })
            }
        } ?? [:]
    }

    @safe fileprivate actor Stream {
        // --- [STATE]

        struct Batch: Sendable {
            let ordinal: UInt64
            let result: Result<Delivery, FileError>
            let rescan: FileEvent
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

            var rescanRoot: URL { volume.map { $0.mount.appending((paths.first ?? FilePath()).components).url } ?? URL(filePath: "/", directoryHint: .isDirectory) }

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
                    let mount = try FileError.catching(as: FileError.system(mountURL.filePath)) { () throws(Errno) in try mountURL.canonical().filePath }
                    paths = [try Self.relativePath(path)]
                    exclusions = try excluded.map(Self.relativePath)
                    let metadata = try FileError.catching(as: FileError.system(mount)) { () throws(Errno) in
                        switch try StatFS(mount).mountPoint {
                        case mount: try mount.stat(followTargetSymlink: false)
                        default: throw .invalidArgument
                        }
                    }
                    let identifier = Result(catching: { try mount.url.resourceValues(forKeys: [.volumeUUIDStringKey]) })[case: \.success]?.volumeUUIDString.flatMap(UUID.init(uuidString:))
                    let device = metadata.deviceID.rawValue
                    switch device {
                    case 0: throw .init(.watchFailed([mount]))
                    default:
                        let database = FSEventsCopyUUIDForDevice(device).map(UUID.init(_:))
                        volume = (mount, device, metadata.inode, database, identifier)
                        scope = database.map { .volume(root: path, database: $0, identifier: identifier) }
                    }
                }
            }

            private static func absolutePath(_ url: URL) throws(FileError) -> FilePath {
                switch FilePath(url) {
                case let path? where path.isAbsolute && FilePath(path.string) == path: path
                default: throw .init(.invalidPath(url))
                }
            }

            private static func relativePath(_ path: FilePath) throws(FileError) -> FilePath {
                switch path.components.first?.kind {
                case .parentDirectory: throw .init(.system(.invalidArgument, at: path))
                case _ where path.isRelative && path.isLexicallyNormal && FilePath(path.string) == path: path
                default: throw .init(.system(.invalidArgument, at: path))
                }
            }
        }

        private enum Flushes {
            case active(Int)
            case stopping(Int)
        }

        let continuation: AsyncStream<Batch>.Continuation
        let queue = DispatchSerialQueue(label: String(reflecting: FileEvent.self))
        private var watch: Watch?
        private var history: History?
        private var handle: Handle?
        private var ordinal: UInt64 = 0
        private var flushes = Flushes.active(0)

        init(continuation: AsyncStream<Batch>.Continuation) { self.continuation = continuation }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        // --- [LIFECYCLE]

        nonisolated func enqueue(_ work: @escaping @Sendable (isolated Stream) -> Void) { queue.async { [self] in assumeIsolated(work) } }

        func start(_ target: Target, since previous: History?, selfEvents: SelfEvents, latency: Duration) {
            do throws(FileError) {
                let watch = try Watch(target)
                self.watch = watch
                switch watch.paths.first {
                case nil: stop()
                case .some where latency < .zero: throw .init(.system(.invalidArgument, at: watch.rescanRoot.filePath))
                case .some:
                    let current: FSEventStreamEventId =
                        switch (watch.scope, watch.volume) {
                        case (nil, _): 0
                        case (.some, nil): FSEventsGetCurrentEventId()
                        case (.some, let volume?): FSEventsGetLastEventIdForDeviceBeforeTime(volume.device, Date.now.timeIntervalSince1970)
                        }
                    let exclusions = Set(watch.exclusions)
                    let resumed = previous.flatMap { history in
                        history.id > 0 && history.id != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) && history.id <= current && history.scope == watch.scope && history.exclusions == exclusions
                            && history.selfEvents == selfEvents ? history : nil
                    }
                    history = resumed ?? watch.scope.map { History(id: current, scope: $0, exclusions: exclusions, selfEvents: selfEvents) }
                    handle = try Handle(watching: watch, since: resumed?.id, selfEvents: selfEvents, latency: latency, for: self)
                    switch watch.volume {
                    case .some where !watch.isMounted: throw .init(.watchFailed([watch.rescanRoot.filePath]))
                    case nil, .some: deliver(.success(resumed == nil ? .fresh(history.flatMap { $0.id > 0 && $0.id != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) ? $0 : nil }) : .resumed))
                    }
                }
            } catch {
                deliver(.failure(error))
                stop()
            }
        }

        func stop() {
            continuation.finish()
            switch flushes {
            case .active(0): handle = nil
            case .active(let count): flushes = .stopping(count)
            case .stopping: ()
            }
        }

        private func deliver(_ result: Result<Delivery, FileError>) {
            let rescan = FileEvent(url: watch?.rescanRoot ?? URL(filePath: "/", directoryHint: .isDirectory), flags: [.mustScanSubDirs, .userDropped], id: 0, inode: nil, documentIdentifier: nil)
            continuation.yield(Batch(ordinal: ordinal, result: result, rescan: rescan))
            ordinal &+= 1
        }

        func publish(_ nativeEvents: [NativeEvent], flags: [FSEventStreamEventFlags]) {
            switch watch {
            case nil: ()
            case let watch?:
                let events = nativeEvents.compactMap { $0.resolved(volumeMount: watch.volume?.mount, root: watch.paths.first ?? FilePath("/")) }
                let interrupted = flags.reduce(into: Flags()) { flags, native in flags.formUnion(Flags(rawValue: native)) }
                let unmounted = !interrupted.isDisjoint(with: [.mount, .unmount, .rootChanged]) && !watch.isMounted
                let incomplete = events.count != flags.count
                let root = watch.rescanRoot
                let changes: Flags = [.itemRenamed, .itemRemoved, .itemCreated]
                let rootChanged =
                    watch.volume != nil && !interrupted.isDisjoint(with: changes) && events.contains { event in !event.flags.isDisjoint(with: changes) && event.url.filePath == root.filePath }
                let delivered =
                    incomplete
                    ? events + [FileEvent(url: root, flags: [.mustScanSubDirs, .userDropped], id: 0, inode: nil, documentIdentifier: nil)]
                    : (unmounted || rootChanged) ? events + [FileEvent(url: root, flags: [.mustScanSubDirs, .rootChanged], id: 0, inode: nil, documentIdentifier: nil)] : events
                history = !unmounted && interrupted.isDisjoint(with: [.rootChanged, .eventIdsWrapped]) ? history : nil
                let checkpoint =
                    delivered.allSatisfy { !$0.mustScanSubDirs }
                    ? history.flatMap { previous -> History? in
                        let reported = events.lazy.filter { !$0.flags.contains(.historyDone) && $0.id != FSEventStreamEventId(kFSEventStreamEventIdSinceNow) }.map(\.id).max()
                        let id = max(previous.id, reported ?? 0)
                        return id > 0 && id != FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
                            ? History(id: id, scope: previous.scope, exclusions: previous.exclusions, selfEvents: previous.selfEvents) : nil
                    } : nil
                history = checkpoint ?? history
                deliver(.success(.events(delivered, checkpoint)))
                switch unmounted ? watch.volume : nil {
                case .some: enqueue { stream in stream.stop() }
                case nil: ()
                }
            }
        }

        func flush() async {
            let address: UInt? =
                switch handle {
                case .some(let handle): unsafe UInt(bitPattern: handle.stream)
                case .none: nil
                }
            switch (address, flushes) {
            case (let address?, .active(let count)):
                flushes = .active(count + 1)
                await withCheckedContinuation { done in
                    DispatchQueue.global(qos: .utility).async {
                        switch unsafe OpaquePointer(bitPattern: address) {
                        case let stream?: unsafe FSEventStreamFlushSync(stream)
                        case nil: ()
                        }
                        done.resume()
                    }
                }
                switch flushes {
                case .active(let count): flushes = .active(count - 1)
                case .stopping(1): handle = nil
                case .stopping(let count): flushes = .stopping(count - 1)
                }
            case (nil, _), (.some, .stopping): ()
            }
        }

        @safe struct Handle: ~Copyable {
            let stream: FSEventStreamRef

            init(watching watch: Watch, since: FSEventStreamEventId?, selfEvents: SelfEvents, latency: Duration, for owner: Stream) throws(FileError) {
                let extended: Int = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateWithDocID
                let watched: Int = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagMarkSelf
                let own: Int =
                    switch selfEvents {
                    case .include: 0
                    case .ignore: kFSEventStreamCreateFlagIgnoreSelf
                    }
                let replay: Int = since == nil ? 0 : kFSEventStreamCreateFlagFullHistory
                var context = unsafe FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(owner).toOpaque(), retain: nil, release: nil, copyDescription: nil)
                let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, eventIds in
                    switch unsafe info {
                    case let info?:
                        let owner: Stream = unsafe Unmanaged<Stream>.fromOpaque(info).takeUnretainedValue()
                        let entries: [[String: Any]] = unsafe Unmanaged<AnyObject>.fromOpaque(eventPaths).takeUnretainedValue() as? [[String: Any]] ?? []
                        let flags = unsafe Array(UnsafeBufferPointer(start: eventFlags, count: count))
                        let ids = unsafe Array(UnsafeBufferPointer(start: eventIds, count: count))
                        let events = FileEvent.parseBatch(entries: entries, flags: flags, ids: ids)
                        owner.assumeIsolated { owner in owner.publish(events, flags: flags) }
                    case nil: ()
                    }
                }
                let paths = watch.paths.map(\.string) as CFArray
                let cursor = since ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
                let interval = latency / .seconds(1)
                let options = FSEventStreamCreateFlags(extended | watched | own | replay)
                let created: FSEventStreamRef? =
                    switch watch.volume {
                    case nil: unsafe FSEventStreamCreate(nil, callback, &context, paths, cursor, interval, options)
                    case let volume?: unsafe FSEventStreamCreateRelativeToDevice(nil, callback, &context, volume.device, paths, cursor, interval, options)
                    }
                let watchFailure = FileError(.watchFailed(watch.volume == nil ? watch.paths : [watch.rescanRoot.filePath]))
                switch unsafe created {
                case nil: throw watchFailure
                case let created?:
                    unsafe FSEventStreamSetDispatchQueue(created, owner.queue)
                    let excluded = watch.exclusions.isEmpty || (unsafe FSEventStreamSetExclusionPaths(created, watch.exclusions.map(\.string) as CFArray))
                    let failure: FileError? = excluded ? ((unsafe FSEventStreamStart(created)) ? nil : watchFailure) : .init(.exclusionFailed(watch.exclusions))
                    switch failure {
                    case nil: unsafe stream = created
                    case let failure?:
                        unsafe FSEventStreamInvalidate(created)
                        unsafe FSEventStreamRelease(created)
                        throw failure
                    }
                }
            }

            deinit {
                unsafe FSEventStreamStop(stream)
                unsafe FSEventStreamInvalidate(stream)
                unsafe FSEventStreamRelease(stream)
            }
        }
    }
}

@available(*, unavailable) extension FileEvent.Watcher.AsyncIterator: Sendable {}

extension UUID {
    fileprivate init(_ identifier: CFUUID) {
        let bytes = CFUUIDGetUUIDBytes(identifier)
        self.init(
            uuid: (
                bytes.byte0, bytes.byte1, bytes.byte2, bytes.byte3, bytes.byte4, bytes.byte5, bytes.byte6, bytes.byte7, bytes.byte8, bytes.byte9, bytes.byte10, bytes.byte11, bytes.byte12,
                bytes.byte13, bytes.byte14, bytes.byte15
            ))
    }
}
