package import CasePaths
package import CoreServices.FSEvents
internal import Darwin
package import Dispatch
package import Errors
package import Foundation
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct FileEvent: Equatable, Sendable {
    package enum SelfEvents: Sendable {
        case include
        case ignore
    }

    package struct Flags: OptionSet, Hashable, Sendable {
        package static let mustScanSubDirs = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs))
        package static let userDropped = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagUserDropped))
        package static let kernelDropped = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagKernelDropped))
        package static let eventIdsWrapped = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagEventIdsWrapped))
        package static let historyDone = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone))
        package static let rootChanged = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged))
        package static let mount = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagMount))
        package static let unmount = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagUnmount))
        package static let itemCreated = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated))
        package static let itemRemoved = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRemoved))
        package static let itemInodeMetaMod = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemInodeMetaMod))
        package static let itemRenamed = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed))
        package static let itemModified = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified))
        package static let itemFinderInfoMod = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemFinderInfoMod))
        package static let itemChangeOwner = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemChangeOwner))
        package static let itemXattrMod = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemXattrMod))
        package static let itemIsFile = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile))
        package static let itemIsDir = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir))
        package static let itemIsSymlink = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsSymlink))
        package static let ownEvent = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagOwnEvent))
        package static let itemIsHardlink = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsHardlink))
        package static let itemIsLastHardlink = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsLastHardlink))
        package static let itemCloned = Self(rawValue: FSEventStreamEventFlags(kFSEventStreamEventFlagItemCloned))

        package let rawValue: FSEventStreamEventFlags

        package init(rawValue: FSEventStreamEventFlags) {
            self.rawValue = rawValue
        }
    }

    package struct History: Codable, Hashable, Sendable {
        package let id: FSEventStreamEventId
        package let databases: Set<UUID>
    }

    @CasePathable
    package enum Delivery: Sendable {
        case fresh(History?)
        case resumed
        case events([FileEvent], History?)
    }

    package struct Watcher: AsyncSequence, Sendable {
        fileprivate let deliveries: AsyncStream<Result<Delivery, DomainError<FileReason>>>
        fileprivate let stream: Stream

        package func makeAsyncIterator() -> AsyncStream<Result<Delivery, DomainError<FileReason>>>.Iterator {
            deliveries.makeAsyncIterator()
        }

        package func flush() async {
            await stream.flush()
        }
    }

    package let url: URL
    package let flags: Flags
    package let id: FSEventStreamEventId
    package let inode: Inode?
    package let documentIdentifier: Int?

    package var mustScanSubDirs: Bool { !flags.isDisjoint(with: [.mustScanSubDirs, .rootChanged]) }

    package static func events(
        of files: [URL],
        since history: History? = nil,
        excluding exclusions: [URL] = [],
        selfEvents: SelfEvents = .include,
        latency: Duration = .zero,
    ) -> Watcher {
        let (deliveries, continuation) = AsyncStream<Result<Delivery, DomainError<FileReason>>>.makeStream()
        let stream = Stream(continuation: continuation, watching: files, since: history)
        stream.enqueue { stream in stream.start(files, excluding: exclusions, selfEvents: selfEvents, latency: latency) }
        continuation.onTermination = { _ in stream.enqueue { stream in stream.handle = nil } }
        return Watcher(deliveries: deliveries, stream: stream)
    }

    package static func events(
        of descriptor: FileDescriptor,
        eventMask: DispatchSource.FileSystemEvent,
    ) throws(Errno) -> AsyncStream<UInt?> {
        let duplicated: Int32 = fcntl(descriptor.rawValue, F_DUPFD_CLOEXEC, 0)
        guard duplicated != -1 else { throw Errno(rawValue: errno) }
        let (events, continuation) = AsyncStream<UInt?>.makeStream()
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: duplicated, eventMask: eventMask)
        source.setRegistrationHandler { continuation.yield(nil) }
        source.setEventHandler { continuation.yield(source.data.rawValue) }
        source.setCancelHandler { _ = Darwin.close(duplicated) }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return events
    }

    package static func presence(of file: URL) -> some AsyncSequence<Result<Bool, DomainError<FileReason>>, Never> & Sendable {
        events(of: [file]).map { delivery in
            delivery.flatMap { _ in Result { () throws(DomainError<FileReason>) in try DomainError<FileReason>.ifPresent(file) { try file.filePath.stat(followTargetSymlink: false) } != nil } }
        }
    }

    package static func written<Value, Failure: Error>(
        _ files: [URL],
        during work: () async throws(Failure) -> Value,
    ) async throws(Failure) -> (value: Value, written: Result<[URL], DomainError<FileReason>>) {
        let before = Result { () throws(DomainError<FileReason>) in try files.map(modifications(of:)) }
        let value = try await work()
        let written = before.flatMap { before in
            Result { () throws(DomainError<FileReason>) in
                try diffModifications(before: before, after: files.map(modifications(of:)), files: files)
            }
        }
        return (value, written)
    }

    static func parseBatch(
        entries: [[String: Any]],
        flags: some Sequence<FSEventStreamEventFlags>,
        ids: some Sequence<FSEventStreamEventId>,
    ) -> [Self] {
        zip(entries, zip(flags, ids)).compactMap { fields, meta in
            guard let path = fields[kFSEventStreamEventExtendedDataPathKey] as? String else { return nil }
            let inode: Inode? = (fields[kFSEventStreamEventExtendedFileIDKey] as? UInt64).map(Inode.init(_:))
            let document: Int? = fields[kFSEventStreamEventExtendedDocIDKey] as? Int
            return Self(url: URL(filePath: path), flags: Flags(rawValue: meta.0), id: meta.1, inode: inode, documentIdentifier: document)
        }
    }

    static func diffModifications(before: [[URL: Date?]], after: [[URL: Date?]], files: [URL]) -> [URL] {
        zip(files, zip(before, after)).compactMap { file, snapshots in
            snapshots.0 == snapshots.1 ? nil : file
        }
    }

    private static func modifications(of document: URL) throws(DomainError<FileReason>) -> [URL: Date?] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        var document = document
        document.removeAllCachedResourceValues()
        return try DomainError<FileReason>.ifPresent(document) { () throws -> [URL: Date?] in
            let root = try document.resourceValues(forKeys: keys.union([.isPackageKey]))
            var failure: (any Error)?
            let enumerator =
                root.isPackage == true
                ? FileManager.default.enumerator(
                    at: document,
                    includingPropertiesForKeys: Array(keys),
                    options: .producesRelativePathURLs,
                    errorHandler: { (_: URL, error: any Error) -> Bool in
                        failure = error
                        return false
                    },
                )
                : nil
            let entries: [URL] = enumerator?.compactMap { (entry: Any) -> URL? in entry as? URL } ?? []
            let inside = try entries.map { (url: URL) throws -> (URL, Date?) in (url, try url.resourceValues(forKeys: keys).contentModificationDate) }
            if let failure { throw failure }
            return Dictionary(uniqueKeysWithValues: [(document, root.contentModificationDate)] + inside)
        } ?? [:]
    }

    @safe fileprivate actor Stream {
        // --- [STATE]

        let continuation: AsyncStream<Result<Delivery, DomainError<FileReason>>>.Continuation
        let resumed: History?
        let origin: History?
        let queue = DispatchSerialQueue(label: String(reflecting: FileEvent.self))
        var handle: Handle?

        init(continuation: AsyncStream<Result<Delivery, DomainError<FileReason>>>.Continuation, watching files: [URL], since history: History?) {
            let read = Result { () throws(DomainError<FileReason>) -> [UUID?] in
                try files.map { (file: URL) throws(DomainError<FileReason>) -> UUID? in
                    let device: dev_t? = try DomainError<FileReason>.ifPresent(file) { try file.filePath.stat().deviceID.rawValue }
                    return device.flatMap(FSEventsCopyUUIDForDevice).map(UUID.init(_:))
                }
            }
            if case .failure(let failure) = read { continuation.yield(.failure(failure)) }
            let databases: Set<UUID>? = read[case: \.success].flatMap { (databases: [UUID?]) -> Set<UUID>? in databases.contains(nil) ? nil : Set(databases.compactMap(\.self)) }
            self.continuation = continuation
            resumed = history.flatMap { (history: History) -> History? in history.databases == databases ? history : nil }
            origin = resumed ?? databases.map { (databases: Set<UUID>) -> History in History(id: FSEventsGetCurrentEventId(), databases: databases) }
        }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        // --- [LIFECYCLE]

        nonisolated func enqueue(_ work: @escaping @Sendable (isolated Stream) -> Void) {
            queue.async { [self] in assumeIsolated(work) }
        }

        func start(_ files: [URL], excluding exclusions: [URL], selfEvents: SelfEvents, latency: Duration) {
            if !files.isEmpty {
                handle = Handle(watching: files, excluding: exclusions, selfEvents: selfEvents, latency: latency, for: self)
            }
            switch handle {
                case .some: continuation.yield(.success(resumed == nil ? .fresh(origin) : .resumed))
                case .none: continuation.finish()
            }
        }

        func flush() {
            switch handle {
                case .some(let handle): unsafe FSEventStreamFlushSync(handle.stream)
                case .none: break
            }
        }

        @safe struct Handle: ~Copyable {
            let stream: FSEventStreamRef

            init?(watching files: [URL], excluding exclusions: [URL], selfEvents: SelfEvents, latency: Duration, for owner: Stream) {
                let extended: Int = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateWithDocID
                let watched: Int = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagMarkSelf
                let own: Int =
                    switch selfEvents {
                        case .include: 0
                        case .ignore: kFSEventStreamCreateFlagIgnoreSelf
                    }
                let replay: Int = owner.resumed == nil ? 0 : kFSEventStreamCreateFlagFullHistory
                var context = unsafe FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(owner).toOpaque(), retain: nil, release: nil, copyDescription: nil)
                let created: FSEventStreamRef? = unsafe FSEventStreamCreate(
                    nil,
                    { stream, info, count, eventPaths, eventFlags, eventIds in
                        guard let info = unsafe info else { return }
                        let owner: Stream = unsafe Unmanaged<Stream>.fromOpaque(info).takeUnretainedValue()
                        let entries: [[String: Any]] = unsafe Unmanaged<AnyObject>.fromOpaque(eventPaths).takeUnretainedValue() as? [[String: Any]] ?? []
                        let flags = unsafe Array(UnsafeBufferPointer(start: eventFlags, count: count))
                        let ids = unsafe Array(UnsafeBufferPointer(start: eventIds, count: count))
                        let events = FileEvent.parseBatch(entries: entries, flags: flags, ids: ids)
                        let latest: FSEventStreamEventId = unsafe FSEventStreamGetLatestEventId(stream)
                        let history: History? = owner.origin.map { (origin: History) -> History in
                            History(id: latest == FSEventStreamEventId(kFSEventStreamEventIdSinceNow) ? origin.id : latest, databases: origin.databases)
                        }
                        owner.continuation.yield(.success(.events(events, history)))
                    },
                    &context,
                    files.map { (file: URL) -> String in file.path(percentEncoded: false) } as CFArray,
                    owner.resumed?.id ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                    latency / .seconds(1),
                    FSEventStreamCreateFlags(extended | watched | own | replay),
                )
                unsafe created.map { (created: FSEventStreamRef) -> Void in unsafe FSEventStreamSetDispatchQueue(created, owner.queue) }
                let exclusionPaths = exclusions.map { (file: URL) -> String in file.path(percentEncoded: false) } as CFArray
                let refusals: [DomainError<FileReason>] =
                    switch unsafe created {
                        case let created? where !exclusions.isEmpty && !(unsafe FSEventStreamSetExclusionPaths(created, exclusionPaths)):
                            exclusions.map { (file: URL) -> DomainError<FileReason> in DomainError<FileReason>(file: file, reason: .exclusionFailed) }
                        case let created? where unsafe FSEventStreamStart(created):
                            []
                        case .some, .none:
                            files.map { (file: URL) -> DomainError<FileReason> in DomainError<FileReason>(file: file, reason: .watchFailed) }
                    }
                guard let created = unsafe created, refusals.isEmpty else {
                    for refusal in refusals { owner.continuation.yield(.failure(refusal)) }
                    if let created = unsafe created {
                        unsafe FSEventStreamInvalidate(created)
                        unsafe FSEventStreamRelease(created)
                    }
                    return nil
                }
                unsafe stream = created
            }

            deinit {
                unsafe FSEventStreamStop(stream)
                unsafe FSEventStreamInvalidate(stream)
                unsafe FSEventStreamRelease(stream)
            }
        }
    }
}

extension UUID {
    package init(_ identifier: CFUUID) {
        let bytes = CFUUIDGetUUIDBytes(identifier)
        self.init(
            uuid: (
                bytes.byte0, bytes.byte1, bytes.byte2, bytes.byte3,
                bytes.byte4, bytes.byte5, bytes.byte6, bytes.byte7,
                bytes.byte8, bytes.byte9, bytes.byte10, bytes.byte11,
                bytes.byte12, bytes.byte13, bytes.byte14, bytes.byte15,
            )
        )
    }
}
