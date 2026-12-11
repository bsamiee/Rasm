internal import CryptoKit
internal import Darwin
internal import Dispatch
internal import Errors
internal import Files
public import Foundation
internal import Logging
internal import Synchronization
internal import System
internal import UniformTypeIdentifiers

// --- [SERVICES] ------------------------------------------------------------------------

public actor ThemeStore {
    // --- [CATALOG]

    fileprivate struct Revision: Equatable, Sendable {
        let metadata: Stat
        let digest: SHA256.Digest?
    }

    public struct SavedDocument: Sendable {
        public let document: ThemeDocument
        public let file: URL
        fileprivate let storeID: UUID
        fileprivate let revision: Revision

        fileprivate func issue(_ error: ThemeError) -> Catalog.Issue {
            Catalog.Issue(file: file, error: error, storeID: storeID, revision: revision)
        }
    }

    public struct Catalog: Sendable {
        public struct Issue: Sendable {
            public let file: URL
            public let error: ThemeError
            fileprivate let storeID: UUID
            fileprivate let revision: Revision?
        }

        public let themes: [UUID: ThemeDocument.Resolved]
        public let issues: [Issue]
        public let entries: [UUID: SavedDocument]
        fileprivate let reserved: Set<UUID>
    }

    private enum IndexedFile {
        case saved(SavedDocument)
        case issue(Catalog.Issue, status: Result<Stat, Errno>)

        var saved: SavedDocument? {
            switch self {
                case .saved(let entry): entry
                case .issue: nil
            }
        }

        var issue: Catalog.Issue? {
            switch self {
                case .saved: nil
                case .issue(let issue, _): issue
            }
        }

        var revision: Revision? {
            switch self {
                case .saved(let entry): entry.revision
                case .issue(let issue, _): issue.revision
            }
        }

        func document() throws(ThemeError) -> ThemeDocument {
            switch self {
                case .saved(let entry): entry.document
                case .issue(let issue, _): throw issue.error
            }
        }

        func matches(_ previous: Self?) -> Bool {
            guard let previous else { return false }
            switch (self, previous) {
                case (.saved(let entry), .saved(let old)):
                    return entry.revision == old.revision
                case (.issue(let issue, let status), .issue(let old, let oldStatus)):
                    guard status == oldStatus, issue.revision == old.revision else { return false }
                    return switch (issue.error.reason, old.error.reason) {
                        case (.filesystem(let cause), .filesystem(let prev)): cause == prev
                        case (.oversizedFile(_, let size), .oversizedFile(_, let prev)): size == prev
                        case (.decoding, .decoding), (.notRegularFile, .notRegularFile), (.staleFile, .staleFile): true
                        default: false
                    }
                default:
                    return false
            }
        }
    }

    // --- [DIRECTORY]

    private enum Scan {
        case directory(reloadBytes: Bool)
        case files(Set<URL>)
    }

    private struct Observation {
        var subscribers: [UUID: AsyncStream<Result<Catalog, ThemeError>>.Continuation] = [:]
        var watcher: (id: UUID, task: Task<Void, Never>)?
    }

    private static let logger = Logger(label: String(reflecting: ThemeStore.self))

    public let directory: URL
    private let moveToTrash: @Sendable (URL) throws -> Void
    private let identity = UUID()
    private let fileExecutor = DispatchSerialQueue(label: String(reflecting: ThemeStore.self))
    private let observation = Mutex(Observation())
    private var indexedFiles: [URL: IndexedFile] = [:]
    private var catalog = Catalog(themes: [:], issues: [], entries: [:], reserved: [])

    public init(directory: URL) {
        self.init(directory: directory) { file in try file.trash() }
    }

    init(directory: URL, moveToTrash: @escaping @Sendable (URL) throws -> Void) {
        self.directory = directory.resolvingSymlinksInPath()
        self.moveToTrash = moveToTrash
    }

    deinit { finishUpdates() }

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        unsafe fileExecutor.asUnownedSerialExecutor()
    }

    // --- [OPERATIONS]

    public func read() throws(ThemeError) -> Catalog {
        try reconcile(in: directory)
    }

    @discardableResult
    public func create(_ document: ThemeDocument) throws(ThemeError) -> URL {
        try coordinateWrite { directory, _ throws(ThemeError) -> URL in
            let catalog = try reconcile(in: directory)
            guard !catalog.reserved.contains(document.id) else {
                throw ThemeError(document: document.id, reason: .duplicateDocument(document.id))
            }
            _ = try document.resolve { id in catalog.entries[id]?.document }
            let created = try publish(id: document.id, data: document.encoded(), in: directory)
            _ = try reconcile(in: directory)
            return created
        }
    }

    public func update(_ document: ThemeDocument, replacing original: SavedDocument) throws(ThemeError) {
        let id = document.id
        guard id == original.document.id else {
            throw ThemeError(document: id, reason: .mismatchedReplacement(original: original.document.id, replacement: id))
        }
        guard identity == original.storeID else {
            throw ThemeError(document: id, reason: .staleDocument(id))
        }
        try coordinateChange(to: original.file) { directory, file throws(ThemeError) in
            guard Self.revision(of: file) == .success(original.revision.metadata) else {
                throw ThemeError(document: id, reason: .staleDocument(id))
            }
            let catalog = try reconcile(in: directory)
            guard catalog.entries[id]?.file.filePath == file.filePath else {
                throw ThemeError(document: id, reason: .staleDocument(id))
            }
            guard document != original.document else {
                try Self.validate(original, at: file)
                return
            }
            _ = try document.resolve { parentID in catalog.entries[parentID]?.document }
            let staged = try Self.stage(document.encoded(), near: file, named: file.lastPathComponent)
            let outcome = Result { () throws(ThemeError) in
                try Self.validate(original, at: file)
                try Self.withFile(file) {
                    _ = try FileManager.default.replaceItemAt(file, withItemAt: staged.file)
                }
            }
            switch outcome {
                case .success:
                    Self.discardStaging(staged.directory, onlyIfEmpty: true)
                case .failure(let error):
                    Self.discardStaging(staged.directory)
                    throw error
            }
            _ = try reconcile(in: directory, .files([file]))
        }
    }

    public func trash(_ entry: SavedDocument) throws(ThemeError) {
        let id = entry.document.id
        guard identity == entry.storeID else {
            throw ThemeError(document: id, reason: .staleDocument(id))
        }
        try coordinateChange(to: entry.file, options: .forDeleting) { directory, file throws(ThemeError) in
            let catalog = try reconcile(in: directory)
            guard catalog.entries[id]?.file.filePath == file.filePath else {
                throw ThemeError(document: id, reason: .staleDocument(id))
            }
            try Self.validate(entry, at: file)
            try Self.withFile(file) { try moveToTrash(file) }
            _ = try reconcile(in: directory)
        }
    }

    public func trash(_ issue: Catalog.Issue) throws(ThemeError) {
        guard identity == issue.storeID, let revision = issue.revision, revision.metadata.type == .regular else {
            throw ThemeError(file: issue.file, reason: .staleFile(issue.file))
        }
        try coordinateChange(to: issue.file, options: .forDeleting) { directory, file throws(ThemeError) in
            let catalog = try reconcile(in: directory, .directory(reloadBytes: true))
            let matches = catalog.issues.contains { current in
                current.file.filePath == file.filePath && current.revision == revision
            }
            guard matches, Self.revision(of: file) == .success(revision.metadata) else {
                throw ThemeError(file: file, reason: .staleFile(file))
            }
            try Self.withFile(file) { try moveToTrash(file) }
            _ = try reconcile(in: directory)
        }
    }

    @discardableResult
    public func importDocument(from file: URL) throws(ThemeError) -> URL {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let original = try Self.readBytes(file).data
        let document = try Self.decode(original, from: file)
        return try coordinateWrite { directory, _ throws(ThemeError) -> URL in
            let initialCatalog = try reconcile(in: directory)
            _ = try document.resolve { parentID in initialCatalog.entries[parentID]?.document }
            func publishCopy(in currentCatalog: Catalog) throws(ThemeError) -> URL {
                let names = Set(currentCatalog.entries.values.lazy.map(\.document.name))
                let suffix = (2...).first { index in !names.contains("\(document.name) \(index)") } ?? 2
                let copy = document.duplicate(name: "\(document.name) \(suffix)")
                _ = try copy.resolve { parentID in currentCatalog.entries[parentID]?.document }
                let published = try publish(id: copy.id, data: copy.encoded(), in: directory)
                _ = try reconcile(in: directory)
                return published
            }
            guard !initialCatalog.reserved.contains(document.id) else {
                return try publishCopy(in: initialCatalog)
            }
            do throws(ThemeError) {
                let published = try publish(id: document.id, data: original, in: directory)
                _ = try reconcile(in: directory)
                return published
            } catch  where error.reason == .duplicateDocument(document.id) {
                return try publishCopy(in: try reconcile(in: directory))
            }
        }
    }

    // --- [OBSERVATION]

    public func updates() throws(ThemeError) -> AsyncStream<Result<Catalog, ThemeError>> {
        let current = try read()
        let id = UUID()
        let (updates, continuation) = AsyncStream<Result<Catalog, ThemeError>>.makeStream(bufferingPolicy: .bufferingNewest(2))
        continuation.yield(.success(current))
        continuation.onTermination = { [weak self] _ in
            self?.removeSubscriber(id)
        }
        let needsWatcher = observation.withLock { state in
            state.subscribers[id] = continuation
            return state.watcher == nil
        }
        if needsWatcher {
            do throws(ThemeError) {
                try startWatcher()
            } catch {
                removeSubscriber(id)
                throw error
            }
        }
        return updates
    }

    private func startWatcher() throws(ThemeError) {
        let parent = directory.deletingLastPathComponent()
        try Self.withFile(parent) { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) }
        observation.withLock { state in
            guard !state.subscribers.isEmpty, state.watcher == nil else { return }
            let watcherID = UUID()
            let task = Task { [weak store = self] in
                for await delivery in FileEvent.events(of: [parent], latency: .milliseconds(150)) {
                    guard !Task.isCancelled, let store, await store.processDelivery(delivery, parent: parent, from: watcherID) else { return }
                }
                store?.finishUpdates(watcherID)
            }
            state.watcher = (watcherID, task)
        }
    }

    private func processDelivery(_ delivery: Result<FileEvent.Delivery, DomainError<FileReason>>, parent: URL, from watcher: UUID) -> Bool {
        let outcome = Result { () throws(ThemeError) in
            let event = try Self.withFile(parent) { try delivery.get() }
            try receive(event, from: watcher)
        }
        if case .failure(let error) = outcome {
            finishUpdates(watcher, throwing: error)
            return false
        }
        return true
    }

    private func receive(_ delivery: FileEvent.Delivery, from watcher: UUID) throws(ThemeError) {
        guard observation.withLock({ state in state.watcher?.id == watcher }) else { return }
        switch delivery {
            case .fresh, .resumed:
                _ = try reconcile(in: directory, .directory(reloadBytes: true))
            case .events(let events, _):
                let lostHistory: FileEvent.Flags = [.userDropped, .kernelDropped, .eventIdsWrapped, .mount, .unmount]
                let rootChanges: FileEvent.Flags = [.itemCreated, .itemRemoved, .itemRenamed]
                let targetDirectoryPath = directory.filePath
                let rootEvents = events.filter { event in event.url.filePath == targetDirectoryPath }
                let reload =
                    events.contains { event in event.mustScanSubDirs || !event.flags.isDisjoint(with: lostHistory) }
                    || rootEvents.contains { event in !event.flags.isDisjoint(with: rootChanges) }
                if reload {
                    _ = try reconcile(in: directory, .directory(reloadBytes: true))
                    return
                }
                let files = Set(events.lazy.map(\.url.standardizedFileURL).filter { url in Self.contains(url, in: self.directory) })
                guard !files.isEmpty || !rootEvents.isEmpty else { return }
                _ = try reconcile(in: directory, files.isEmpty ? .directory(reloadBytes: false) : .files(files))
        }
    }

    private nonisolated func removeSubscriber(_ id: UUID) {
        let task = observation.withLock { state -> Task<Void, Never>? in
            guard state.subscribers.removeValue(forKey: id) != nil, state.subscribers.isEmpty else { return nil }
            let task = state.watcher?.task
            state.watcher = nil
            return task
        }
        task?.cancel()
    }

    private nonisolated func finishUpdates(_ id: UUID? = nil, throwing error: ThemeError? = nil) {
        let active = observation.withLock { state -> Observation in
            guard id == nil || state.watcher?.id == id else { return Observation() }
            let active = state
            state = Observation()
            return active
        }
        active.watcher?.task.cancel()
        for continuation in active.subscribers.values {
            if let error { continuation.yield(.failure(error)) }
            continuation.finish()
        }
    }

    // --- [RECONCILIATION]

    private func reconcile(in directory: URL, _ scan: Scan = .directory(reloadBytes: false)) throws(ThemeError) -> Catalog {
        try validateDirectory(directory)
        switch scan {
            case .directory(let reloadBytes):
                let files = try Self.themeFiles(in: directory)
                let entries = Dictionary(
                    uniqueKeysWithValues: files.map { file in
                        (file, index(file, at: Self.revision(of: file), previous: indexedFiles[file], reloadBytes: reloadBytes))
                    }
                )
                let changed = entries.count != indexedFiles.count || entries.contains { file, updated in !updated.matches(indexedFiles[file]) }
                if changed { install(entries) }
                return catalog
            case .files(let files):
                let statuses = files.map { file in (file: file, status: Self.revision(of: file)) }
                let needsFullReload = statuses.contains { _, status in
                    guard case .failure(let error) = status else { return false }
                    return error != .noSuchFileOrDirectory
                }
                guard !needsFullReload else {
                    return try reconcile(in: directory, .directory(reloadBytes: true))
                }
                let removedFiles = Set(
                    statuses.compactMap { file, status -> URL? in
                        guard case .failure = status else { return nil }
                        return file
                    }
                )
                let replacements = Dictionary(
                    uniqueKeysWithValues: statuses.compactMap { file, status -> (URL, IndexedFile)? in
                        if case .failure = status { return nil }
                        return (file, index(file, at: status, previous: indexedFiles[file], reloadBytes: true))
                    }
                )
                let removedExisting = removedFiles.contains { file in indexedFiles[file] != nil }
                let updatedExisting = replacements.contains { file, updated in !updated.matches(indexedFiles[file]) }
                if removedExisting || updatedExisting {
                    let merged =
                        indexedFiles
                        .filter { key, _ in !removedFiles.contains(key) }
                        .merging(replacements) { _, rhs in rhs }
                    install(merged)
                }
                return catalog
        }
    }

    private func install(_ files: [URL: IndexedFile]) {
        indexedFiles = files
        let savedDocuments = files.values.compactMap(\.saved)
        let fileIssues = files.values.compactMap(\.issue)
        let candidates = Dictionary(grouping: savedDocuments, by: \.document.id)
        let unique = candidates.compactMapValues { matches in matches.count == 1 ? matches.first : nil }
        let duplicateIssues = candidates.flatMap { id, matches -> [Catalog.Issue] in
            matches.count > 1 ? matches.map { match in match.issue(ThemeError(document: id, reason: .duplicateDocument(id))) } : []
        }
        var memo: [UUID: Result<ThemeDocument.Resolved, ThemeError>] = [:]
        let resolvedEntries = unique.values
            .sorted(using: KeyPathComparator(\.file.lastPathComponent))
            .map { source in
                (source: source, result: source.document.resolve(lookingUp: { id in unique[id]?.document }, memo: &memo))
            }
        let themes = Dictionary(
            uniqueKeysWithValues: resolvedEntries.compactMap { entry -> (UUID, ThemeDocument.Resolved)? in
                guard case .success(let theme) = entry.result else { return nil }
                return (entry.source.document.id, theme)
            }
        )
        let resolutionIssues = resolvedEntries.compactMap { entry -> Catalog.Issue? in
            guard case .failure(let error) = entry.result else { return nil }
            return entry.source.issue(error)
        }
        let allIssues = (fileIssues + duplicateIssues + resolutionIssues)
            .sorted(using: KeyPathComparator(\.file.lastPathComponent))
        catalog = Catalog(
            themes: themes,
            issues: allIssues,
            entries: unique,
            reserved: Set(candidates.keys),
        )
        let subscribers = observation.withLock { state in Array(state.subscribers.values) }
        for continuation in subscribers { continuation.yield(.success(catalog)) }
    }

    private func index(_ file: URL, at status: Result<Stat, Errno>, previous: IndexedFile?, reloadBytes: Bool) -> IndexedFile {
        enum ReadSample {
            case unchanged(IndexedFile)
            case loaded(metadata: Stat, data: Data)
        }
        let readResult = Result { () throws(ThemeError) -> ReadSample in
            let metadata = try Self.withFile(file) { try status.get() }
            return try Self.withReader(file) { descriptor, opened in
                guard opened == metadata else {
                    throw ThemeError(file: file, reason: .staleFile(file))
                }
                if !reloadBytes, let previous, previous.revision?.metadata == opened {
                    return .unchanged(previous)
                }
                return .loaded(metadata: opened, data: try Self.readBytes(file, from: descriptor, at: opened))
            }
        }
        switch readResult {
            case .success(.unchanged(let entry)):
                return entry
            case .success(.loaded(let metadata, let data)):
                let revision = Revision(metadata: metadata, digest: SHA256.hash(data: data))
                if let previous, previous.revision == revision { return previous }
                let decoded = Result { () throws(ThemeError) -> ThemeDocument in
                    guard let previous, previous.revision?.digest == revision.digest else {
                        return try Self.decode(data, from: file)
                    }
                    return try previous.document()
                }
                return switch decoded {
                    case .success(let document):
                        .saved(SavedDocument(document: document, file: file, storeID: identity, revision: revision))
                    case .failure(let error):
                        .issue(Catalog.Issue(file: file, error: error, storeID: identity, revision: revision), status: status)
                }
            case .failure(let error):
                let revision: Revision? =
                    switch (error.reason, status) {
                        case (.oversizedFile, .success(let metadata)) where metadata.size > ThemeDocument.maximumDocumentBytes:
                            Revision(metadata: metadata, digest: nil)
                        default:
                            nil
                    }
                return .issue(Catalog.Issue(file: file, error: error, storeID: identity, revision: revision), status: status)
        }
    }

    // --- [FILES]

    private func coordinateChange(
        to candidate: URL,
        options: NSFileCoordinator.WritingOptions = [],
        _ operation: (URL, URL) throws(ThemeError) -> Void,
    ) throws(ThemeError) {
        try coordinateWrite(file: candidate, options: options) { directory, file throws(ThemeError) in
            guard let file, file.filePath == candidate.filePath, Self.contains(file, in: directory) else {
                throw ThemeError(file: candidate, reason: .staleFile(candidate))
            }
            try operation(directory, file)
        }
    }

    private func coordinateWrite<Value>(
        file: URL? = nil,
        options: NSFileCoordinator.WritingOptions = [],
        _ operation: (URL, URL?) throws(ThemeError) -> Value,
    ) throws(ThemeError) -> Value {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var outcome: Result<Value, ThemeError>?
        switch file {
            case let file?:
                unsafe coordinator.coordinate(
                    writingItemAt: directory,
                    options: [],
                    writingItemAt: file,
                    options: options,
                    error: &coordinationError,
                ) { directory, file in
                    outcome = Result { () throws(ThemeError) in try operation(directory, file) }
                }
            case nil:
                unsafe coordinator.coordinate(writingItemAt: directory, error: &coordinationError) { directory in
                    outcome = Result { () throws(ThemeError) in try operation(directory, nil) }
                }
        }
        guard let outcome else {
            throw ThemeError(file: file ?? directory, reason: .coordination(directory: directory, file: file, cause: coordinationError))
        }
        return try outcome.get()
    }

    private func validateDirectory(_ directory: URL) throws(ThemeError) {
        guard directory.isFileURL, directory.resolvingSymlinksInPath().filePath == self.directory.filePath else {
            throw ThemeError(file: directory, reason: .invalidDirectory(directory))
        }
    }

    private static func themeFiles(in directory: URL) throws(ThemeError) -> [URL] {
        let entries = try withFile(directory) {
            try directory.ifPresent {
                try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            }
        }
        return Array((entries ?? []).lazy.filter(Self.isThemeFile).map(\.standardizedFileURL))
    }

    private static func revision(of file: URL) -> Result<Stat, Errno> {
        Result { () throws(Errno) -> Stat in
            normalized(try file.filePath.stat(followTargetSymlink: false))
        }
    }

    private static func normalized(_ metadata: Stat) -> Stat {
        var revision = metadata
        revision.st_atim = metadata.st_mtim
        return revision
    }

    private static func validate(_ entry: SavedDocument, at file: URL) throws(ThemeError) {
        let id = entry.document.id
        guard revision(of: file) == .success(entry.revision.metadata) else {
            throw ThemeError(document: id, reason: .staleDocument(id))
        }
        let sample = try readBytes(file)
        guard sample.revision == entry.revision.metadata,
            SHA256.hash(data: sample.data) == entry.revision.digest,
            revision(of: file) == .success(sample.revision)
        else {
            throw ThemeError(document: id, reason: .staleDocument(id))
        }
    }

    private func publish(id: UUID, data: Data, in directory: URL) throws(ThemeError) -> URL {
        try Self.withFile(directory) { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
        let stem = id.uuidString
        let staged = try Self.stage(data, near: directory, named: stem)
        defer { Self.discardStaging(staged.directory) }
        func attemptPublish(attempt: Int) throws(ThemeError) -> URL {
            let name = attempt == 1 ? stem : "\(stem)-\(attempt)"
            let file = directory.appending(component: name).appendingPathExtension(for: .json)
            switch Result(catching: { () throws(Errno) in try staged.file.filePath.rename(to: file.filePath, options: .exclusive) }) {
                case .success:
                    return file
                case .failure(let error) where error == .fileExists:
                    if case .success(let sample) = Result(catching: { () throws(ThemeError) in try Self.readBytes(file) }),
                        case .success(let existing) = Result(catching: { () throws(ThemeError) in try Self.decode(sample.data, from: file) }),
                        existing.id == id
                    {
                        throw ThemeError(document: id, reason: .duplicateDocument(id))
                    }
                    return try attemptPublish(attempt: attempt + 1)
                case .failure(let error):
                    throw ThemeError(file: file, reason: .filesystem(cause: error as NSError))
            }
        }
        return try attemptPublish(attempt: 1)
    }

    private static func stage(_ data: Data, near destination: URL, named name: String) throws(ThemeError) -> (directory: URL, file: URL) {
        let directory = try withFile(destination) {
            try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        }
        let file = directory.appending(component: name)
        if case .failure(let error) = Result(catching: { try data.write(to: file, options: .withoutOverwriting) }) {
            discardStaging(directory)
            throw ThemeError(file: file, reason: .filesystem(cause: error as NSError))
        }
        return (directory, file)
    }

    private static func discardStaging(_ directory: URL, onlyIfEmpty: Bool = false) {
        let removal: Result<Void, any Error> =
            onlyIfEmpty
            ? Result {
                let status: Int32 = unsafe directory.filePath.withPlatformString { path in unsafe rmdir(path) }
                let failure = status == 0 ? nil : Errno(rawValue: errno)
                if let failure, failure != .noSuchFileOrDirectory { throw failure }
            }
            : Result {
                _ = try directory.ifPresent { try FileManager.default.removeItem(at: directory) }
            }
        if case .failure(let error) = removal {
            logger.warning("Retained theme staging directory", metadata: ["error": "\(error.localizedDescription)"])
        }
    }

    private static func isThemeFile(_ file: URL) -> Bool {
        guard !file.lastPathComponent.hasPrefix(".") else { return false }
        return UTType(filenameExtension: file.pathExtension)?.conforms(to: .json) == true
    }

    private static func contains(_ file: URL, in directory: URL) -> Bool {
        file.isFileURL && file.deletingLastPathComponent().filePath == directory.filePath && isThemeFile(file)
    }

    private static func withReader<Value>(_ file: URL, _ read: (FileDescriptor, Stat) throws -> Value) throws(ThemeError) -> Value {
        guard file.isFileURL else { throw ThemeError(file: file, reason: .invalidFileURL(file)) }
        return try withFile(file) {
            let descriptor = try FileDescriptor.open(file.filePath, .readOnly, options: [.noFollow, .nonBlocking, .closeOnExec])
            return try descriptor.closing {
                let info = normalized(try descriptor.stat())
                guard info.type == .regular else { throw ThemeError(file: file, reason: .notRegularFile(file)) }
                let flags = fcntl(descriptor.rawValue, F_GETFL)
                guard flags != -1, fcntl(descriptor.rawValue, F_SETFL, flags & ~O_NONBLOCK) != -1 else {
                    throw Errno(rawValue: errno)
                }
                return try read(descriptor, info)
            }
        }
    }

    private static func readBytes(_ file: URL) throws(ThemeError) -> (data: Data, revision: Stat) {
        try withReader(file) { descriptor, info in (try readBytes(file, from: descriptor, at: info), info) }
    }

    private static func readBytes(_ file: URL, from descriptor: FileDescriptor, at info: Stat) throws -> Data {
        let limit = ThemeDocument.maximumDocumentBytes
        guard info.size <= limit else { throw ThemeError(file: file, reason: .oversizedFile(file, bytes: info.size)) }
        let capacity = min(max(Int(info.size), 0) + 1, limit + 1)
        var buffer = Data(count: capacity)
        var offset = 0
        while offset < capacity {
            let count = try unsafe buffer.withUnsafeMutableBytes { bytes -> Int in
                let slice = unsafe UnsafeMutableRawBufferPointer(rebasing: bytes[offset..<capacity])
                do {
                    return try unsafe descriptor.read(into: slice, retryOnInterrupt: true)
                } catch let error as Errno where error == .wouldBlock {
                    return try unsafe descriptor.read(into: slice, retryOnInterrupt: true)
                }
            }
            guard count > 0 else { break }
            offset += count
        }
        guard offset <= limit else {
            throw ThemeError(file: file, reason: .oversizedFile(file, bytes: Int64(offset)))
        }
        guard Int64(offset) == info.size, normalized(try descriptor.stat()) == info else {
            throw ThemeError(file: file, reason: .staleFile(file))
        }
        return offset == buffer.count ? buffer : buffer.prefix(offset)
    }

    private static func decode(_ data: Data, from file: URL) throws(ThemeError) -> ThemeDocument {
        try withFile(file) {
            do {
                return try JSONDecoder().decode(ThemeDocument.self, from: data)
            } catch let cause as DecodingError {
                throw ThemeError(file: file, reason: .decoding(cause: cause as NSError))
            }
        }
    }

    private static func withFile<Value>(_ file: URL, _ operation: () throws -> Value) throws(ThemeError) -> Value {
        do {
            return try operation()
        } catch {
            throw ThemeError(file: file, error)
        }
    }
}
