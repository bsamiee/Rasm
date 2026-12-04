package import CoreServices
package import Dispatch
package import Foundation
package import System

// --- [MODELS] --------------------------------------------------------------------------

package struct FileEvent: Sendable {
    package struct Flags: OptionSet, Sendable {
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
        package let devices: Set<UUID>
    }

    package let url: URL
    package let flags: Flags
    package let id: FSEventStreamEventId
    package let inode: Inode?

    package var mustScanSubDirs: Bool { !flags.isDisjoint(with: [.mustScanSubDirs, .rootChanged]) }

    package static func events(
        of files: [URL],
        since history: History? = nil,
        excluding exclusions: [URL] = [],
        ignoringSelf: Bool = false,
    ) -> AsyncStream<Result<[Self], FileFailure>> {
        let (events, continuation) = AsyncStream<Result<[Self], FileFailure>>.makeStream()
        let watcher = Watcher(continuation: continuation)
        watcher.enqueue { watcher in watcher.start(files, since: history, excluding: exclusions, ignoringSelf: ignoringSelf) }
        continuation.onTermination = { _ in watcher.enqueue { watcher in watcher.stream = nil } }
        return events
    }

    package static func events(of handle: FileHandle, eventMask: DispatchSource.FileSystemEvent) -> AsyncStream<DispatchSource.FileSystemEvent> {
        let (events, continuation) = AsyncStream<DispatchSource.FileSystemEvent>.makeStream()
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: handle.fileDescriptor, eventMask: eventMask)
        source.setRegistrationHandler { continuation.yield([]) }
        source.setEventHandler { continuation.yield(source.data) }
        source.setCancelHandler { withExtendedLifetime(handle) {} }
        continuation.onTermination = { _ in source.cancel() }
        source.activate()
        return events
    }

    package static func presence(of file: URL) -> some AsyncSequence<Result<Bool, FileFailure>, Never> & Sendable {
        events(of: [file]).map { batch in
            batch.flatMap { _ in Result { () throws(FileFailure) in try FileFailure.ifPresent(file) { try FilePath(file.path(percentEncoded: false)).stat(followTargetSymlink: false) } != nil } }
        }
    }

    package static func written<Value, Failure: Error>(
        _ files: [URL],
        during work: () async throws(Failure) -> Value,
    ) async throws(Failure) -> (value: Value, written: Result<[URL], FileFailure>) {
        let before = Result { () throws(FileFailure) in try files.map(modifications(of:)) }
        let value = try await work()
        let written = before.flatMap { before in
            Result { () throws(FileFailure) in try zip(files, before).filter { file, held throws(FileFailure) in try modifications(of: file) != held }.map(\.0) }
        }
        return (value, written)
    }

    private static func modifications(of document: URL) throws(FileFailure) -> [URL: Date?] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        var document = document
        document.removeAllCachedResourceValues()
        return try FileFailure.ifPresent(document) { () throws -> [URL: Date?] in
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

    @safe private actor Watcher {
        // --- [STATE]

        private let continuation: AsyncStream<Result<[FileEvent], FileFailure>>.Continuation
        private let queue = DispatchSerialQueue(label: String(reflecting: FileEvent.self))
        var stream: Stream?

        init(continuation: AsyncStream<Result<[FileEvent], FileFailure>>.Continuation) {
            self.continuation = continuation
        }

        nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe queue.asUnownedSerialExecutor() }

        // --- [LIFECYCLE]

        nonisolated func enqueue(_ work: @escaping @Sendable (isolated Watcher) -> Void) {
            queue.async { [self] in assumeIsolated(work) }
        }

        func start(_ files: [URL], since history: History?, excluding exclusions: [URL], ignoringSelf: Bool) {
            guard !files.isEmpty else {
                continuation.finish()
                return
            }
            let resumed: History?
            do throws(FileFailure) {
                resumed = try history.flatMap { (history: History) throws(FileFailure) -> History? in
                    try History(of: files, after: [])?.devices == history.devices ? history : nil
                }
            } catch {
                continuation.yield(.failure(error))
                resumed = nil
            }
            stream = Stream(watching: files, since: resumed, excluding: exclusions, ignoringSelf: ignoringSelf, for: self)
            guard stream == nil else {
                if resumed == nil { continuation.yield(.success([])) }
                return
            }
            for file in files { continuation.yield(.failure(FileFailure(file: file, reason: .unwatched))) }
            continuation.finish()
        }

        @safe struct Stream: ~Copyable {
            let handle: FSEventStreamRef

            init?(watching files: [URL], since history: History?, excluding exclusions: [URL], ignoringSelf: Bool, for watcher: Watcher) {
                let flags: Int = kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagUseExtendedData | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot
                let own: Int = kFSEventStreamCreateFlagMarkSelf | (ignoringSelf ? kFSEventStreamCreateFlagIgnoreSelf : 0)
                let replay: Int = history == nil ? 0 : kFSEventStreamCreateFlagFullHistory
                var context = unsafe FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(watcher).toOpaque(), retain: nil, release: nil, copyDescription: nil)
                guard
                    let created = unsafe FSEventStreamCreate(
                        nil,
                        { _, info, count, eventPaths, eventFlags, eventIds in
                            let entries = unsafe Unmanaged<AnyObject>.fromOpaque(eventPaths).takeUnretainedValue() as? [[String: Any]] ?? []
                            let flags = unsafe UnsafeBufferPointer(start: eventFlags, count: count)
                            let ids = unsafe UnsafeBufferPointer(start: eventIds, count: count)
                            let events = entries.indices.compactMap { (index: Int) -> FileEvent? in
                                let inode = (entries[index][kFSEventStreamEventExtendedFileIDKey] as? NSNumber).map { (number: NSNumber) -> Inode in Inode(number.uint64Value) }
                                return (entries[index][kFSEventStreamEventExtendedDataPathKey] as? String).map { (path: String) -> FileEvent in
                                    unsafe FileEvent(url: URL(filePath: path), flags: Flags(rawValue: flags[index]), id: ids[index], inode: inode)
                                }
                            }
                            unsafe info.map { (info: UnsafeMutableRawPointer) -> Watcher in unsafe Unmanaged<Watcher>.fromOpaque(info).takeUnretainedValue() }?.continuation.yield(.success(events))
                        },
                        &context,
                        files.map { (file: URL) -> String in file.path(percentEncoded: false) } as CFArray,
                        history?.id ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                        0,
                        FSEventStreamCreateFlags(flags | own | replay),
                    )
                else { return nil }
                unsafe FSEventStreamSetDispatchQueue(created, watcher.queue)
                guard
                    unsafe exclusions.isEmpty
                        || FSEventStreamSetExclusionPaths(created, exclusions.map { (file: URL) -> String in file.path(percentEncoded: false) } as CFArray),
                    unsafe FSEventStreamStart(created)
                else {
                    unsafe FSEventStreamInvalidate(created)
                    unsafe FSEventStreamRelease(created)
                    return nil
                }
                unsafe handle = created
            }

            deinit {
                unsafe FSEventStreamStop(handle)
                unsafe FSEventStreamInvalidate(handle)
                unsafe FSEventStreamRelease(handle)
            }
        }
    }
}

extension FileEvent.History {
    package init?(of files: [URL], after events: [FileEvent]) throws(FileFailure) {
        let devices: [UUID?] = try files.map { (file: URL) throws(FileFailure) -> UUID? in
            let device: dev_t? = try FileFailure.ifPresent(file) { try FilePath(file.path(percentEncoded: false)).stat().deviceID.rawValue }
            return device.flatMap(FSEventsCopyUUIDForDevice).map { (uuid: CFUUID) -> UUID in unsafe UUID(uuid: unsafeBitCast(CFUUIDGetUUIDBytes(uuid), to: uuid_t.self)) }
        }
        guard !devices.contains(nil) else { return nil }
        let delivered: FSEventStreamEventId? = events.map(\.id).filter { (id: FSEventStreamEventId) -> Bool in id != 0 }.max()
        self.init(id: delivered ?? FSEventsGetCurrentEventId(), devices: Set(devices.compactMap(\.self)))
    }
}
